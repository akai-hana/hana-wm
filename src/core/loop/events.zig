//! X event dispatch and main poll loop: dispatches X11 events, OS signals,
//! config reload, and timer sources.

const std = @import("std");

const core = @import("core");
const xcb = core.xcb;
const masks = @import("masks");

const log = std.log.scoped(.events);
const trace = @import("trace");
const config = @import("config");
const scale = @import("dpi");
const hz = @import("hz");
const keybinds = @import("keybinds");
const keys = @import("keys");
const mouse = @import("mouse");
const window = @import("window");
const focus = @import("focus");

const pipeline = @import("pipeline");
const reconcile = @import("reconcile");
const session = @import("session");
const spawn = @import("spawn");
const build_options = @import("build_options");
const surfaces = @import("surfaces").Surfaces;
const process = @import("process");
const reload = @import("reload");

const fd_xcb = 0;
const fd_signal = 1;

// Event dispatch budget per XCB batch so signals/timers are not starved.
const max_events_per_batch: usize = 128;

// Cap for the post-batch drain of XCB's internal event queue.
const max_queued_drain: usize = 256;

const EventHandler = *const fn (event: *anyopaque) void;

// Single event table: handler and window-field offset are generated at
// comptime from this list, so the dispatch and trace tables cannot drift.
// Handler and offset sets differ in both directions; a null field marks the
// absent side (e.g. MappingNotify has no window; FocusOut is trace-only).
const EventSpec = struct {
    code: u8,
    handler: ?EventHandler,
    /// Window-id byte offset; null when the event has no window or no entry.
    window_offset: ?u8,
};

const event_specs = [_]EventSpec{
    .{ .code = xcb.XCB_ENTER_NOTIFY, .handler = asHandler(window.handleEnterNotify), .window_offset = 12 },
    .{ .code = xcb.XCB_LEAVE_NOTIFY, .handler = asHandler(window.handleLeaveNotify), .window_offset = 12 },
    // FocusIn reasserts model focus; FocusOut stays trace-only.
    .{ .code = xcb.XCB_FOCUS_IN, .handler = asHandler(window.handleFocusIn), .window_offset = 4 },
    .{ .code = xcb.XCB_FOCUS_OUT, .handler = null, .window_offset = 4 },

    .{ .code = xcb.XCB_MAP_REQUEST, .handler = asHandler(window.handleMapRequest), .window_offset = 8 },
    .{ .code = xcb.XCB_CONFIGURE_REQUEST, .handler = asHandler(window.handleConfigureRequest), .window_offset = 8 },
    .{ .code = xcb.XCB_UNMAP_NOTIFY, .handler = asHandler(window.handleUnmapNotify), .window_offset = 8 },
    .{ .code = xcb.XCB_DESTROY_NOTIFY, .handler = asHandler(handleDestroyNotify), .window_offset = 8 },
    .{ .code = xcb.XCB_CLIENT_MESSAGE, .handler = asHandler(window.handleClientMessage), .window_offset = 4 },
    .{ .code = xcb.XCB_CONFIGURE_NOTIFY, .handler = asHandler(handleConfigureNotify), .window_offset = 8 },

    .{ .code = xcb.XCB_KEY_PRESS, .handler = asHandler(keys.handleKeyPress), .window_offset = 12 },
    .{ .code = xcb.XCB_KEY_RELEASE, .handler = asHandler(keys.handleKeyRelease), .window_offset = 12 },
    .{ .code = xcb.XCB_BUTTON_PRESS, .handler = asHandler(mouse.handleButtonPress), .window_offset = 12 },
    .{ .code = xcb.XCB_BUTTON_RELEASE, .handler = asHandler(mouse.handleButtonRelease), .window_offset = 12 },
    .{ .code = xcb.XCB_MOTION_NOTIFY, .handler = asHandler(mouse.handleMotionNotify), .window_offset = 12 },
    .{ .code = xcb.XCB_PROPERTY_NOTIFY, .handler = asHandler(handlePropertyNotify), .window_offset = 4 },
    .{ .code = xcb.XCB_EXPOSE, .handler = asHandler(handleExpose), .window_offset = 4 },

    // MappingNotify has a handler and no window field.
    .{ .code = xcb.XCB_MAPPING_NOTIFY, .handler = asHandler(handleMappingNotify), .window_offset = null },

    // Trace-only codes: ignored for dispatch but still carry a window.
    .{ .code = xcb.XCB_VISIBILITY_NOTIFY, .handler = null, .window_offset = 4 },
    .{ .code = xcb.XCB_REPARENT_NOTIFY, .handler = null, .window_offset = 8 },
    .{ .code = xcb.XCB_CREATE_NOTIFY, .handler = null, .window_offset = 8 },
    .{ .code = xcb.XCB_GRAVITY_NOTIFY, .handler = null, .window_offset = 8 },
    .{ .code = xcb.XCB_CIRCULATE_NOTIFY, .handler = null, .window_offset = 8 },
};

/// Dispatch table size covering every core event code up to MappingNotify (34).
const dispatch_table_len = 36;

comptime {
    for (event_specs, 0..) |a, i| {
        if (a.code >= dispatch_table_len)
            @compileError("event spec code exceeds dispatch_table_len");
        for (event_specs[i + 1 ..]) |b| {
            if (a.code == b.code)
                @compileError("duplicate code in the event table");
        }
    }
}

const dispatch_table = blk: {
    var table: [dispatch_table_len]?EventHandler = @splat(null);
    for (event_specs) |spec| table[spec.code] = spec.handler;
    break :blk table;
};

const window_offset_table = blk: {
    var table: [dispatch_table_len]?u8 = @splat(null);
    for (event_specs) |spec| table[spec.code] = spec.window_offset;
    break :blk table;
};

/// Casts a `fn(*T) void` handler to `EventHandler` after a comptime shape check.
inline fn asHandler(comptime f: anytype) EventHandler {
    const info = @typeInfo(@TypeOf(f)).@"fn";
    if (info.param_types.len != 1)
        @compileError(
            "event handler must take exactly one parameter, got " ++
                @typeName(@TypeOf(f)),
        );
    if (info.param_types[0] == null or @typeInfo(info.param_types[0].?) != .pointer)
        @compileError(
            "event handler's parameter must be a single-item pointer, got " ++
                @typeName(@TypeOf(f)),
        );
    if (info.return_type != void)
        @compileError("event handler must return void, got " ++ @typeName(@TypeOf(f)));
    return @ptrCast(&f);
}

fn handleExpose(event: *anyopaque) void {
    const e = core.eventCast(*xcb.xcb_expose_event_t, event);
    surfaces.handleExpose(e);
}

fn handlePropertyNotify(event: *anyopaque) void {
    const e = core.eventCast(*xcb.xcb_property_notify_event_t, event);
    window.handlePropertyNotify(e);
}

fn handleConfigureNotify(event: *anyopaque) void {
    const e = core.eventCast(*xcb.xcb_configure_notify_event_t, event);
    // A self-resize while parked undoes the park; mark it for the next reconcile.
    // Filtering to managed windows avoids a lookup for every configure event.
    if (window.isValidManagedWindow(e.window)) reconcile.markParkedDirty(e.window);
    window.dispatchAll(.notifyConfigureIfPending, .{ e.window, e.width, e.height });
}

/// Delegates to window.zig's destroy path; `unmanageWindow` owns the single
/// `onWindowGone` fan-out before unregistering. `pub` for the destroy test.
pub fn handleDestroyNotify(event: *anyopaque) void {
    const e = core.eventCast(*xcb.xcb_destroy_notify_event_t, event);
    window.handleDestroyNotify(e);
}

/// On a keyboard mapping change, rebuild the keycode table and refresh grabs.
fn handleMappingNotify(event: *anyopaque) void {
    const e = core.eventCast(*xcb.xcb_mapping_notify_event_t, event);
    if (keybinds.handleMappingNotify(e.request == xcb.XCB_MAPPING_KEYBOARD))
        keybinds.grabKeybindings(keybinds.resolvedKeybinds());
}

/// True for the RandR extension event window (base and base+1). `code` must
/// already have the SendEvent bit stripped.
fn isRandrEvent(code: u8) bool {
    // randrFirstEvent is 0 until detection arms at boot.
    const r = hz.randrFirstEvent();
    return (r != 0 and code >= r and code <= r + 1);
}

/// Pure routing decision, testable without an X connection. `.unknown` is past
/// the core table; `.ignore` is a known code with no handler.
pub const Route = enum { core, randr, ignore, unknown };

/// Routes a raw event byte. Bit 7 is the SendEvent flag and is stripped first:
/// EWMH clients send events like _NET_WM_STATE via XSendEvent (33 | 0x80), so
/// rejecting bytes >= 0x80 would drop native-fullscreen requests. Masking is
/// safe because clients only receive events they selected.
pub fn routeFor(event_type: u8) Route {
    const code = masks.coreEventType(event_type);
    if (isRandrEvent(code)) return .randr;
    if (code >= dispatch_table.len) return .unknown;
    return if (dispatch_table[code] != null) .core else .ignore;
}

fn dispatch(event_type: u8, event: *anyopaque) void {
    // Type 0 is an error pseudo-event for a failed unchecked request.
    if (event_type == 0) {
        log.warn("Unchecked XCB request failed", .{});
        return;
    }

    switch (routeFor(event_type)) {
        .ignore, .unknown => {},
        .randr => {
            // Re-read the changed screen geometry and DPI before the surface
            // path; a mode-change burst pays the round-trip only once.
            if (core.refreshScreenGeometry(core.getState().conn)) {
                const cs = core.getState();
                core.setDpi(scale.detectDpi(cs.conn, cs.screen));
            }
            // Raw event carries the CRTC mode id for cached rate lookup.
            hz.handleRandrNotifyEvent(event);
        },
        .core => dispatch_table[masks.coreEventType(event_type)].?(event),
    }
}

/// Dispatches an owned event, freeing it after the handler runs.
fn dispatchOwned(event: *anyopaque) void {
    defer std.c.free(event);
    // Opt-in per-window dispatch-order trace; cheap when disabled.
    const t = eventType(event);
    if (trace.enabled()) {
        const win = eventWindowFor(t, event);
        if (trace.watches(win)) trace.inbound(t, win);
    }
    dispatch(t, event);
}

/// Window id for trace filtering, read via the generated offset table.
pub fn eventWindowFor(t: u8, event: *anyopaque) u32 {
    const raw: [*]const u8 = @ptrCast(event);
    const code = masks.coreEventType(t);
    const base: usize = if (code < window_offset_table.len)
        window_offset_table[code] orelse return no_window
    else
        return no_window;
    return @as(u32, raw[base]) | (@as(u32, raw[base + 1]) << 8) |
        (@as(u32, raw[base + 2]) << 16) | (@as(u32, raw[base + 3]) << 24);
}

/// Window id reported when an event has no window (never a real XID).
pub const no_window: u32 = 0;

/// X11 event type byte (first byte of every XCB event).
inline fn eventType(e: anytype) u8 {
    return @as(*u8, @ptrCast(e)).*;
}

// Re-exec hand-off: persist the session first (failure aborts the hand-off),
// disconnect X so the successor cannot inherit the root grab, then exec.
fn handleReexec() !void {
    const cs = core.getState();
    log.info("Re-executing new binary", .{});

    const path = try session.defaultStatePath(cs.alloc);
    // Free path on error/abort exits; execNext never returns.
    defer cs.alloc.free(path);
    try session.save(cs.alloc, pipeline.state(), path);

    // Handoff pins the frozen last-good config snapshot alongside the binary.
    const exec_handoff = process.currentHandoff(path, config.reexecSnapshotPathZ()) orelse {
        log.err("Re-exec aborted: executable path unknown", .{});
        return error.ExecutablePathUnknown;
    };

    xcb.xcb_disconnect(cs.conn);
    process.execNext(exec_handoff);
}

/// Shared drain for the batch poll and queued-event loops. Motion runs collapse
/// to their newest member; the terminating non-motion is charged and dispatched
/// immediately after it to preserve order.
fn drainEvents(
    conn: core.Connection,
    budget: *usize,
    comptime cap: usize,
    comptime pull: anytype,
) void {
    while (budget.* < cap) {
        const event = pull(conn) orelse break;
        budget.* += 1;
        if (!isMotion(event)) {
            dispatchOwned(event);
            continue;
        }
        var newest = event;
        var pause: ?*xcb.xcb_generic_event_t = null;
        collapseMotionRun(&newest, &pause, conn, budget, cap, pull);
        dispatchOwned(newest);
        if (pause) |p| {
            // Stashing did not charge budget, so `p` still fits.
            budget.* += 1;
            dispatchOwned(p);
        }
    }
}

fn isMotion(e: *xcb.xcb_generic_event_t) bool {
    const code = masks.coreEventType(eventType(e));
    // RandR on the masked code; see isRandrEvent.
    if (isRandrEvent(code)) return false;
    return code == xcb.XCB_MOTION_NOTIFY;
}

/// Collapses a motion run: adopts newer motions into `newest` and charges
/// budget; returns the first non-motion undelivered/unclaimed in `pause` so
/// the caller can dispatch it after `newest`. `pub` for the coalescing test.
pub fn collapseMotionRun(
    newest: anytype,
    pause: *?*xcb.xcb_generic_event_t,
    conn: core.Connection,
    budget: *usize,
    comptime cap: usize,
    comptime pull: anytype,
) void {
    while (budget.* < cap) {
        const next = pull(conn) orelse break;
        if (!isMotion(next)) {
            pause.* = next;
            break;
        }
        std.c.free(newest.*);
        newest.* = next;
        budget.* += 1;
    }
}

// Drains pending XCB events for this batch, then runs post-batch housekeeping.
fn handleXcbEvents() void {
    const conn = core.getState().conn;

    // Snapshot facts before dispatch/drains; batch-end border sweep compares after.
    const facts_before = core.getState().facts;

    // Cap dispatches per batch; unread events stay in the socket for next poll.
    var dispatched: usize = 0;
    drainEvents(
        conn,
        &dispatched,
        max_events_per_batch,
        xcb.xcb_poll_for_event,
    );

    // Drain XCB's internal queue too so events buffered past the batch cap
    // are not stranded until the next poll; motion runs collapse here as well.
    var extra: usize = 0;
    drainEvents(
        conn,
        &extra,
        max_queued_drain,
        xcb.xcb_poll_for_queued_event,
    );

    // Drain spawn pipes so a spawn registering in the same wakeup precedes map.
    spawn.drainPendingSpawns();

    // Post-batch stages are order-sensitive:
    // 0. Coalesced property refresh (before repaint, which reads the title fact).
    window.flushPropertyRefresh();

    // 1. Repaint the bar (before focus settle can generate EnterNotify).
    surfaces.updateIfDirty();

    // 2. Focus settle after drains so suppressed EnterNotify events are filtered.
    focus.drainTilingOpSettle();

    // 3. Border sweep only when facts changed (last, after model-mutating stages).
    if (!std.meta.eql(facts_before, core.getState().facts)) window.updateWorkspaceBorders();

    _ = xcb.xcb_flush(conn);
}

/// Latch for once-per-burst poll-error logging; every failure still backs off.
pub const PollBackoff = struct {
    latched: bool = false,

    /// Returns true once per failure burst (caller logs only on the leading edge).
    pub fn note(self: *PollBackoff, failed: bool) bool {
        if (!failed) {
            self.latched = false;
            return false;
        }
        if (self.latched) return false;
        self.latched = true;
        return true;
    }
};

/// One backoff pause after a failed poll (EINTR-safe sleep).
fn pollBackoffSleep() void {
    core.sleepMs(poll_error_backoff_ms);
}

/// Backoff delay between failed poll iterations.
const poll_error_backoff_ms = 75;

/// Whether a poll wake must drain X events this iteration: X readable, or a
/// signal/spawn/timeout wake during which X events could have arrived.
pub fn shouldDrainX(xcb_revents: i16, signal_revents: i16, spawn_ready: bool, ready: usize) bool {
    const poll_in = std.posix.POLL.IN;
    return (xcb_revents & poll_in) != 0 or
        (signal_revents & poll_in) != 0 or spawn_ready or ready == 0;
}

pub fn run() void {
    const cs = core.getState();
    const x_fd: std.posix.fd_t = xcb.xcb_get_file_descriptor(cs.conn);
    // A dead connection reports fd -1; end the session instead of hanging.
    if (x_fd < 0) {
        log.err("X connection is no longer usable (fd={d}); ending the event loop", .{x_fd});
        process.quit();
        return;
    }
    const signal_fd: std.posix.fd_t = process.readFd();

    // Fixed x/signal slots stay first; spawn-pipe slots are rebuilt each round.
    var poll_buf: [2 + spawn.max_read_fds]std.posix.pollfd = undefined;
    var spawn_fds: [spawn.max_read_fds]std.posix.fd_t = undefined;
    var poll_backoff: PollBackoff = .{};
    poll_buf[fd_xcb] = .{ .fd = x_fd, .events = std.posix.POLL.IN, .revents = 0 };
    poll_buf[fd_signal] = .{ .fd = signal_fd, .events = std.posix.POLL.IN, .revents = 0 };

    // Timer sources are fixed for the loop's lifetime.
    var source_buf: [2]Source = undefined;
    var n_sources: usize = 0;
    // Stuck-spawn deadlines are a core timer so idle loops still sweep them.
    source_buf[n_sources] = spawn.nextDeadlineMs;
    n_sources += 1;
    if (build_options.has_bar) {
        source_buf[n_sources] = surfaces.pollTimeoutMs;
        n_sources += 1;
    }
    const loop_timers: Timers = .{ .sources = source_buf[0..n_sources] };

    while (process.running.load(.acquire)) {
        // Rebuild the poll set each round so post-boot spawn pipes join it.
        const rds = spawn.readFds(&spawn_fds);
        for (rds, 2..) |fd, i| poll_buf[i] = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
        const fds: []std.posix.pollfd = poll_buf[0 .. 2 + rds.len];

        // No active deadline blocks until an fd is ready; timeout drains spawns.
        const poll_timeout_ms: i32 = loop_timers.deadlineMs() orelse -1;

        const poll_rc = std.os.linux.poll(fds.ptr, fds.len, poll_timeout_ms);
        const ready: usize = switch (std.posix.errno(poll_rc)) {
            .SUCCESS => @intCast(poll_rc),
            .INTR => continue,
            else => |err| {
                if (poll_backoff.note(true)) {
                    log.err("poll error: {s}; backing off {d}ms per failed iteration", .{
                        @errorName(std.posix.unexpectedErrno(err)),
                        poll_error_backoff_ms,
                    });
                }
                pollBackoffSleep();
                continue;
            },
        };
        _ = poll_backoff.note(false);

        // Drain signals before consuming flags so the flags see this wakeup.
        if ((fds[fd_signal].revents & std.posix.POLL.IN) != 0)
            process.drainAndDispatch(signal_fd);

        // Drain spawn pipes on output/error/hangup, and on timeout for stuck sweeps.
        var spawn_ready = false;
        for (fds[2..]) |pf| {
            if ((pf.revents & (std.posix.POLL.IN | std.posix.POLL.ERR | std.posix.POLL.HUP)) != 0)
                spawn_ready = true;
        }
        if (spawn_ready or poll_rc == 0) spawn.drainPendingSpawns();

        // Consume reload every iteration; reload before re-exec so a chained
        // bind validates and snapshots before the successor boots.
        if (process.consumeReload())
            reload.handleConfigReload() catch |err| log.err("Reload failed: {}", .{err});

        if (process.consumeReexec())
            handleReexec() catch |err| log.err("Re-exec failed: {}", .{err});

        if (ready == 0 and poll_timeout_ms >= 0) {
            surfaces.onPollWakeup();
            _ = xcb.xcb_flush(cs.conn);
        } else if ((fds[fd_xcb].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP)) != 0) {
            log.err("X11 connection error, shutting down", .{});
            break;
        }

        // Nonblocking drain on non-X wakes too so mid-handling X events don't strand.
        if (shouldDrainX(fds[fd_xcb].revents, fds[fd_signal].revents, spawn_ready, ready))
            handleXcbEvents();

        // Deferred RandR redetect does blocking round-trips, so run outside dispatch.
        hz.runPendingRedetect(cs.conn);

        surfaces.updateClock();
    }
}

/// One timer source: null means no wakeup wanted, otherwise milliseconds.
pub const Source = *const fn () ?i32;

/// Registered timer sources, reduced on demand (multiple sources may narrow
/// the deadline, so all are consulted).
pub const Timers = struct {
    sources: []const Source,

    /// Nearest wakeup across every source, or null when none wants one.
    pub fn deadlineMs(self: Timers) ?i32 {
        var nearest: ?i32 = null;
        for (self.sources) |source| {
            const ms = source() orelse continue;
            if (nearest == null or ms < nearest.?) nearest = ms;
        }
        return nearest;
    }
};
