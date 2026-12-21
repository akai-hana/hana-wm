//! Process-wide XCB state and shared types.
//! Must call core.init() before any module accesses core.getState().

const std = @import("std");
const composed = @import("composed");
const scaling = @import("scaling");
const build_options = @import("build_options");
const xcbmod = @import("xcb");
const log = std.log.scoped(.core);
pub const xcb = xcbmod.xcb;

/// X11 keysym constants, matching <X11/keysymdef.h>. Cast to xcb_keysym_t with @backingInt.
pub const XK = enum(u32) {
    BackSpace = 0xff08,
    Tab = 0xff09,
    Return = 0xff0d,
    Escape = 0xff1b,
    Home = 0xff50,
    Left = 0xff51,
    Right = 0xff53,
    End = 0xff57,
    Delete = 0xffff,
};

pub const Connection = xcbmod.Connection;
pub const Screen = xcbmod.Screen;
pub const eventCast = xcbmod.eventCast;
pub const WindowId = @import("model").WindowId;
pub const WorkspaceId = @import("model").WorkspaceId;
pub const isValidWorkspaceIndex = @import("model").isValidWorkspaceIndex;

/// Why keyboard focus is temporarily withheld from a window.
pub const FocusSuppressReason = enum { none, window_spawn, tiling_operation };

// conn, screen, root, and alloc are written once during startup; config is a
// heap pointer swapped atomically on reload. Bundled into one optional State so
// any access before init() panics cleanly.
pub const State = struct {
    conn: Connection,
    screen: Screen,
    root: WindowId,
    alloc: std.mem.Allocator,
    dpi_info: f32 = baseline_dpi,
    config: *composed.Config,
    facts: Facts = .{},
};

/// Monotonic fact revisions bumped by the module owning each fact; consumers
/// diff against their last-seen value to decide what to redraw.
pub const Facts = struct {
    focus_rev: u32 = 0,
    window_rev: u32 = 0,
    fullscreen_rev: u32 = 0,
    layout_rev: u32 = 0,
    /// Bumped on every live-config swap, including the initial one, so tables
    /// of pointers into the config can detect staleness without dereferencing.
    config_rev: u32 = 0,
};

fn factAccessors(comptime field: []const u8) type {
    return struct {
        pub inline fn rev() u32 {
            return @field(getState().facts, field);
        }
        pub inline fn bump() void {
            @field(getState().facts, field) +%= 1;
        }
    };
}

pub const focus = factAccessors("focus_rev");
pub const window = factAccessors("window_rev");
pub const fullscreen = factAccessors("fullscreen_rev");
pub const layout = factAccessors("layout_rev");
pub const config_rev = factAccessors("config_rev");

pub inline fn tilingEnabled() bool {
    return build_options.has_tiling;
}

/// Scaled tiling border width in pixels (config fact).
pub inline fn borderWidth() u16 {
    if (comptime !build_options.has_tiling) return 0; // neutral: no tiled chrome
    const cs = getState();
    return scaling.scaleBorderWidth(cs.config.tiling.border_width, cs.screen.height_in_pixels);
}

var state: ?State = null;

const Phase = enum { uninit, model_ready };
var phase: Phase = .uninit;

/// Records that the model pipeline is live. Does NOT require core.init(): a
/// headless fixture has no X connection yet still needs a model.
pub inline fn markModelReady() void {
    phase = .model_ready;
}

/// True once core.init() ran, i.e. State (conn/screen/config/alloc) is live.
pub inline fn isReady() bool {
    return state != null;
}

/// True once the model exists and state()/mut() are safe.
pub inline fn isModelReady() bool {
    return phase == .model_ready;
}

pub inline fn getState() *State {
    if (state) |*s| return s;
    @panic("core: getState() called before init()");
}

/// Establishes process-wide core state. Called once after the X connection is
/// open and config is loaded. Takes ownership of the config pointer.
pub fn init(
    conn: Connection,
    screen: Screen,
    root: WindowId,
    alloc: std.mem.Allocator,
    config: *composed.Config,
    initial_dpi: f32,
) void {
    std.debug.assert(state == null);
    state = .{
        .conn = conn,
        .screen = screen,
        .root = root,
        .alloc = alloc,
        .config = config,
        .dpi_info = initial_dpi,
    };
}

/// Re-reads the current screen size and writes it into the cached `Screen`,
/// returning true if it actually changed. Deliberately does NOT reconcile
/// (called from event dispatch; a reconcile takes the X grab).
pub fn refreshScreenGeometry(conn: Connection) bool {
    const st = getState();
    const cookie = xcb.xcb_get_geometry(conn, st.root);
    const geom = xcb.xcb_get_geometry_reply(conn, cookie, null) orelse return false;
    defer std.c.free(geom);
    return applyScreenGeometry(st.screen, @intCast(geom.*.width), @intCast(geom.*.height));
}

/// Comparison+apply half of `refreshScreenGeometry`: true iff `new_w/new_h`
/// differ from cached pixel dimensions. Only pixel dimensions change.
pub fn applyScreenGeometry(screen: Screen, new_w: u16, new_h: u16) bool {
    if (new_w == screen.width_in_pixels and new_h == screen.height_in_pixels) return false;
    log.info(
        "Screen geometry changed: {d}x{d} -> {d}x{d}",
        .{ screen.width_in_pixels, screen.height_in_pixels, new_w, new_h },
    );
    screen.width_in_pixels = new_w;
    screen.height_in_pixels = new_h;
    return true;
}

/// Deinit and free the config box `State` owns.
pub fn deinitOwnedConfig() void {
    const cs = &state.?;
    cs.config.deinit(cs.alloc);
    cs.alloc.destroy(cs.config);
}

/// Swap in a freshly allocated config box and release the displaced one.
pub fn replaceOwnedConfig(new_config: *composed.Config) void {
    deinitOwnedConfig();
    state.?.config = new_config;
    // Bumped AFTER the swap and free: consumers compare it to decide whether a
    // pointer they hold is still live.
    config_rev.bump();
}

pub fn dpi() f32 {
    return getState().dpi_info;
}

pub fn setDpi(v: f32) void {
    getState().dpi_info = v;
}

/// Standard DPI for a 1x display; all scale factors are relative to this.
pub const baseline_dpi: f32 = 96.0;

// clock_gettime with a best-effort fallback to the other clock id, then nanos.
fn clockNs(clock_id: std.os.linux.clockid_t) u64 {
    var ts: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(clock_id, &ts) != 0) {
        const fallback_id: std.os.linux.clockid_t =
            if (clock_id == .MONOTONIC) .REALTIME else .MONOTONIC;
        if (std.os.linux.clock_gettime(fallback_id, &ts) != 0)
            ts = .{ .sec = 0, .nsec = 0 };
    }
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub inline fn monotonicNs() u64 {
    return clockNs(.MONOTONIC);
}

pub inline fn monotonicMs() i64 {
    return @intCast(monotonicNs() / std.time.ns_per_ms);
}

pub inline fn realtimeMs() i64 {
    return @intCast(realtimeNs() / std.time.ns_per_ms);
}

pub inline fn realtimeNs() u64 {
    return clockNs(.REALTIME);
}

/// Sleeps for `ms` milliseconds, resuming after EINTR.
pub fn sleepMs(ms: u64) void {
    const ns = ms * std.time.ns_per_ms;
    var req = std.os.linux.timespec{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    var rem = std.os.linux.timespec{ .sec = 0, .nsec = 0 };
    while (true) {
        const rc = std.os.linux.nanosleep(&req, &rem);
        if (std.posix.errno(rc) != .INTR) break;
        req = rem;
    }
}
