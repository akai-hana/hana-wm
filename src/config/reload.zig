//! Config reload: load, validate, atomically swap, and rebuild subsystems.

const std = @import("std");
const core = @import("core");
const log = std.log.scoped(.reload);
const config = @import("config");
const keybinds = @import("keybinds");
const window = @import("window");
const admission = @import("admission");
const seed = @import("model_config");
const surfaces = @import("surfaces").Surfaces;

pub const Decision = enum { fail_keep_old, reject_keep_old, apply_new };

pub fn decide(loaded: bool, source: config.DefaultSource) Decision {
    if (!loaded) return .fail_keep_old;
    return if (source == .user) .apply_new else .reject_keep_old;
}

pub fn handleConfigReload() !void {
    log.info("Reload requested", .{});
    const cs = core.getState();

    var source: config.DefaultSource = .fallback;
    // Reload always reads the live config tree, never the re-exec snapshot.
    var new_config = config.loadConfigDefault(cs.alloc, &source, false) catch |err| {
        // A failed load never produced a config to swap: keep the live one
        // and let the caller report the error.
        std.debug.assert(decide(false, source) == .fail_keep_old);
        return err;
    };
    const new_ptr = cs.alloc.create(@TypeOf(new_config)) catch |err| {
        new_config.deinit(cs.alloc);
        return err;
    };
    new_ptr.* = new_config;
    var committed = false;
    defer if (!committed) {
        new_ptr.deinit(cs.alloc);
        cs.alloc.destroy(new_ptr);
    };

    switch (decide(true, source)) {
        .apply_new => {},
        .reject_keep_old => {
            log.err("Config reload rejected: no user config file found. " ++
                "Keeping current config (the embedded fallback is boot-only)", .{});
            return;
        },
        .fail_keep_old => {
            // `decide(true, ...)` never yields this arm; if the table ever
            // changes, keep the live config rather than crashing the WM.
            log.err("Config reload: unexpected keep-old decision after a successful load; keeping current config", .{});
            return;
        },
    }

    // Detect before swap: the swap releases the old config.
    const changes = config.detectChanges(cs.config, new_ptr);

    core.replaceOwnedConfig(new_ptr);
    committed = true;

    // Resolve keybinds after the swap so the resolver stamps the new config_rev.
    keybinds.buildKeybinds(new_ptr.core.keybindings.items);
    config.refreshSnapshot(cs.alloc);

    surfaces.onReload();
    seed.reloadAndReconcile();
    // Sweep borders after reconcile so they dedup against fresh geometry.
    window.reloadBorders();
    admission.buildRulesMap();

    if (changes.keys) keybinds.grabKeybindings(keybinds.resolvedKeybinds());

    log.info("Reload complete (keys={})", .{changes.keys});
}
