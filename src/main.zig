//! Main entry point: early config modes or X11 window-manager boot and loop.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const core = @import("core");
const xcb = core.xcb;
const events = @import("events");
const config = @import("config");
const diagnostics = @import("diagnostics");
const composed = @import("composed");
const scale = @import("dpi");
const hz = @import("hz");
const surfaces = @import("surfaces").Surfaces;
const xkb = @import("xkb");
const keybinds = @import("keybinds");
const cursor = @import("cursor");
const window = @import("window");
const seed = @import("model_config");
const pipeline = @import("pipeline");
const process = @import("process");
const admission = @import("admission");
const session = @import("session");
const atoms = @import("atoms");
const requests = @import("requests");

const alloc = std.heap.c_allocator;
const log = std.log.scoped(.main);
/// Debug keeps full diagnostics; release keeps only errors (config warnings
/// can be retained with `-Dconfig-warn`).
const log_warn_available = builtin.mode == .debug;

/// Config-family scopes whose warn sites `-Dconfig-warn` retains in release.
const config_warn_scopes: []const std.log.ScopeLevel = if (build_options.config_warn and !log_warn_available) &.{
    .{ .scope = .config, .level = .warn },
    .{ .scope = .parser, .level = .warn },
    .{ .scope = .document, .level = .warn },
    .{ .scope = .knob, .level = .warn },
    .{ .scope = .color, .level = .warn },
    .{ .scope = .discover, .level = .warn },
    .{ .scope = .fallback, .level = .warn },
    .{ .scope = .binds, .level = .warn },
    .{ .scope = .action_names, .level = .warn },
    .{ .scope = .reload, .level = .warn },
    .{ .scope = .snapshot, .level = .warn },
    .{ .scope = .model_config, .level = .warn },
} else &.{};

pub const std_options: std.Options = .{
    .log_level = if (log_warn_available) .debug else .err,
    .log_scope_levels = config_warn_scopes,
    .enable_segfault_handler = log_warn_available,
    .allow_stack_tracing = log_warn_available,
    .signal_stack_size = if (log_warn_available) (1 << 18) else null,
    .logFn = logFn,
};

/// Process-wide log sink: captures into `--check-config`'s bag and prints
/// "[scope] message" (tag baked into the format to avoid `defaultLog`'s own scope prefix).
fn logFn(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    diagnostics.capture(message_level, scope, format, args);
    std.log.defaultLog(message_level, .default, "[{t}] " ++ format, .{scope} ++ args);
}

const check_line_buf = 1024;

/// Pre-X11 command-line modes (checked before any connection or WM claim).
const EarlyMode = enum {
    none,
    check_config,
    dump_config_schema,

    /// Scans argv once (excluding argv[0]); `--check-config` wins if both are set.
    fn fromArgs(args: std.process.Args) EarlyMode {
        var check_config = false;
        var dump_schema = false;
        var it = std.process.Args.Iterator.init(args);
        _ = it.skip(); // argv[0]
        while (it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--check-config")) check_config = true;
            if (std.mem.eql(u8, arg, "--dump-config-schema")) dump_schema = true;
        }
        if (check_config) return .check_config;
        if (dump_schema) return .dump_config_schema;
        return .none;
    }
};

/// Runs `--check-config` and exits: 0 clean, 1 diagnostics, 2 cannot validate
/// (diagnostics compiled out or config unreadable).
fn runCheckConfig() noreturn {
    if (comptime !log_warn_available and !build_options.config_warn) {
        std.debug.print(
            "hana --check-config: config diagnostics are compiled out of this build ({s}); rebuild with -Doptimize=Debug or -Dconfig-warn to validate\n",
            .{@tagName(builtin.mode)},
        );
        std.process.exit(2);
    }
    var diag: diagnostics.Diagnostics = .{ .allocator = alloc };
    defer diag.deinit();
    // Load failure (I/O, OOM) is "cannot validate" (2), not "bad config" (1).
    config.checkConfig(alloc, &diag) catch |err| {
        std.debug.print("hana --check-config: could not load config: {}\n", .{err});
        std.process.exit(2);
    };
    const n = diag.count();
    var buf: [check_line_buf]u8 = undefined;
    for (diag.items.items) |d| {
        // Clipped lines carry a marker so truncation is never mistaken for the full text.
        const line = diagnostics.Diagnostics.line(d, &buf);
        std.debug.print("{s}{s}\n", .{ line.text, if (line.truncated) "  [truncated]" else "" });
    }
    std.debug.print("hana --check-config: {d} diagnostic(s) in the loaded config\n", .{n});
    std.process.exit(if (n == 0) 0 else 1);
}

/// Prints the comptime knob schema JSON; needs no config, file, or display.
fn runDumpConfigSchema() noreturn {
    const io = std.Options.debug_io;
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    // A failed stdout write must not exit 0.
    w.interface.writeAll(composed.knob_schema_json ++ "\n") catch std.process.exit(1);
    w.flush() catch std.process.exit(1);
    std.process.exit(0);
}

pub fn main(init: std.process.Init) !void {
    switch (EarlyMode.fromArgs(init.minimal.args)) {
        .none => {},
        .check_config => runCheckConfig(),
        .dump_config_schema => runDumpConfigSchema(),
    }

    const x = try connectToX();
    defer x.deinit();

    // Atom cache must be populated before DPI detection resolves RESOURCE_MANAGER.
    try atoms.initAtomCache(x.conn);

    try xkb.initXkb(x.conn);
    defer xkb.deinitXkb();

    var loaded_config = try config.load(alloc);

    // Explicit config DPI overrides Xft.dpi / physical-size detection.
    const dpi = if (loaded_config.core.dpi) |configured|
        configured
    else
        scale.detectDpi(x.conn, x.screen);

    // Heap-allocated so reload can swap the config pointer atomically.
    const config_ptr = blk: {
        const p = alloc.create(composed.Config) catch |err| {
            // Release config internals if the box allocation fails.
            loaded_config.deinit(alloc);
            return err;
        };
        // Block-scoped: cancelled once ownership transfers to `core`.
        errdefer {
            p.destroy();
            loaded_config.deinit(alloc);
        }
        p.* = loaded_config;
        break :blk p;
    };

    // core.init takes ownership of config_ptr; defer frees it on every exit
    // (reloads release the displaced box via core.replaceOwnedConfig).
    core.init(x.conn, x.screen, x.root, alloc, config_ptr, dpi);
    defer core.deinitOwnedConfig();

    hz.ensureRefreshRateDetected(x.conn);

    // Cursor and grabs read live core/config state, so run after core.init.
    cursor.setup(x.conn, x.screen);
    keybinds.grabMouseButtons();

    keybinds.buildKeybinds(config_ptr.core.keybindings.items);
    defer keybinds.deinitKeybinds();

    // Resolve the exec path before any reload/reexec request; allocations are
    // process-lifetime.
    process.init();

    requests.advertiseEwmhSupport(x.conn, x.screen, x.root);

    try process.setup();
    defer process.deinit();

    keybinds.grabKeybindings(keybinds.resolvedKeybinds());
    try window.init(alloc);
    defer window.deinit();

    pipeline.init();
    seed.seedParamsFromConfig();

    // Non-fatal; deinit tolerates a half-completed init.
    surfaces.init() catch |err| log.err("surface init failed: {}", .{err});
    defer surfaces.deinit();

    requests.flush(x.conn);
    log.info("hana booted up successfully!", .{});

    // Re-exec session hand-off: restore_env gates adoption and is read once.
    const restore_path_z = process.restorePathFromEnv();
    if (restore_path_z) |path_z| {
        admission.adoptSession(std.mem.span(path_z));
    } else {
        session.discardOrphan(alloc);
    }

    events.run();

    // Retire the restore file: adopted XIDs can be recycled after exit.
    if (restore_path_z) |path_z| {
        std.Io.Dir.deleteFileAbsolute(std.Options.debug_io, std.mem.span(path_z)) catch |err| switch (err) {
            error.FileNotFound => {},
            else => log.warn("Could not remove restore file: {}", .{err}),
        };
    }
    log.info("Shutting down gracefully...", .{});
}

/// Owned X connection. `xcb_disconnect` on an errored connection can crash,
/// so teardown goes through `disconnectIfHealthy`.
const XSession = struct {
    conn: core.Connection,
    screen: core.Screen,
    root: core.WindowId,

    fn deinit(self: XSession) void {
        disconnectIfHealthy(self.conn);
    }
};

/// Disconnects only a healthy connection; a request failure may mean the
/// connection already errored mid-flight.
fn disconnectIfHealthy(conn: core.Connection) void {
    if (xcb.xcb_connection_has_error(conn) != 0) return;
    xcb.xcb_disconnect(conn);
}

fn connectToX() !XSession {
    const conn = xcb.xcb_connect(null, null) orelse return error.X11ConnectionFailed;

    if (xcb.xcb_connection_has_error(conn) != 0) {
        log.err("X11 connection failed", .{});
        return error.X11ConnectionFailed;
    }

    // Live connection: release on every later exit path.
    errdefer disconnectIfHealthy(conn);

    const screen = xcb.xcb_setup_roots_iterator(
        xcb.xcb_get_setup(conn),
    ).data orelse return error.X11ScreenFailed;

    // Claim SubstructureRedirectMask on the root window to become the WM.
    try requests.claimWindowManagerRole(conn, screen.*.root);

    return .{ .conn = conn, .screen = screen, .root = screen.*.root };
}
