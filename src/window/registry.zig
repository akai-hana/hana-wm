//! Window binding layer over the generated `window_modules` registry:
//! fan-out and per-family first-match dispatch. Inside `src/window/**`,
//! callers import `registry` directly; outside, `window.zig` re-exports it.

const std = @import("std");

const model = @import("model");
const contract = @import("window.contract");
const dispatch = @import("contract_dispatch");
const window_mods = @import("window_modules").modules;

/// Test seam counting `onWindowGone` fan-outs; idempotent hooks otherwise
/// cannot distinguish one fire from two. Comptime-gated so other hooks pay nothing.
pub var onWindowGone_fires: usize = 0;

/// Runs a hook on every module that binds it.
pub fn dispatchAll(
    comptime field: std.meta.FieldEnum(contract.WindowModule),
    args: anytype,
) void {
    if (comptime field == .onWindowGone) onWindowGone_fires += 1;
    dispatch.callAll(contract.WindowModule, window_mods[0..], field, args);
}

/// Replays a per-window ext blob: claimed module name first, then legacy
/// ordinal, then magic-byte scan across all modules.
pub fn deserializeWindowExt(
    claimed_name: ?[]const u8,
    legacy_ordinal: ?usize,
    win: u32,
    payload: []const u8,
    m: *model.Model,
) bool {
    if (claimed_name) |name| {
        for (window_mods) |mod| {
            if (!std.mem.eql(u8, mod.name, name)) continue;
            if (mod.deserializeWindow) |f| {
                if (f(win, payload, m)) return true;
            }
            break;
        }
    } else if (legacy_ordinal) |ordinal| {
        if (ordinal < window_mods.len) {
            if (window_mods[ordinal].deserializeWindow) |f| {
                if (f(win, payload, m)) return true;
            }
        }
    }
    for (window_mods) |mod| {
        if (mod.deserializeWindow) |f| {
            if (f(win, payload, m)) return true;
        }
    }
    return false;
}

/// Per-family dispatch over one `WindowModule` family struct. Lookups return
/// a pointer into the static registry.
fn Family(comptime family_field: []const u8, comptime F: type) type {
    return struct {
        const Self = @This();

        inline fn hooksOf(m: *const contract.WindowModule) *const F {
            return &@field(m.*, family_field);
        }

        pub fn providerOf(comptime field: std.meta.FieldEnum(F)) ?*const F {
            for (&window_mods) |*m| {
                const hooks = hooksOf(m);
                if (@field(hooks.*, @tagName(field)) != null) return hooks;
            }
            return null;
        }

        pub fn callHook(comptime field: std.meta.FieldEnum(F), args: anytype) void {
            if (Self.providerOf(field)) |hooks| @call(.auto, @field(hooks.*, @tagName(field)).?, args);
        }

        pub fn callHookBool(comptime field: std.meta.FieldEnum(F), args: anytype) bool {
            if (Self.providerOf(field)) |hooks| return @call(.auto, @field(hooks.*, @tagName(field)).?, args);
            return false;
        }

        pub fn dispatchAll(comptime field: std.meta.FieldEnum(F), args: anytype) void {
            for (&window_mods) |*m| {
                if (@field(hooksOf(m).*, @tagName(field))) |f| @call(.auto, f, args);
            }
        }

        pub fn dispatchFirstTrue(comptime field: std.meta.FieldEnum(F), args: anytype) bool {
            for (&window_mods) |*m| {
                if (@field(hooksOf(m).*, @tagName(field))) |f| if (@call(.auto, f, args)) return true;
            }
            return false;
        }
    };
}

/// Single-binder families; at-most-one binder is asserted at comptime.
pub const hide = Family("hide", contract.HideHooks);
pub const covering = Family("covering", contract.CoveringHooks);
pub const workspaces = Family("workspaces", contract.WorkspacesHooks);
pub const floating = Family("floating", contract.FloatingHooks);
pub const drag = Family("drag", contract.DragHooks);
pub const command = Family("command", contract.CommandHooks);
pub const borders = Family("borders", contract.BordersHooks);
