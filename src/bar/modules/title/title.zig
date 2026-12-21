//! Title bar segment: focused window title on the status bar, with a split
//! view when minimized windows are present.

const hz = @import("hz");

const bar_config = @import("bar.config");
const types = @import("types");

const segmod = @import("segment");
const geom = @import("geom");
const vocab = @import("vocab");
const contract = @import("bar.contract");
const core = @import("core");

/// The whole scroll decoration for one frame.
pub const Scroll = struct {
    /// Sub-pixel x offset for the title head (0 = resting).
    off: f32,
    /// Period in px: the offset wraps at this, and the scrolled run is
    /// [x0, x0 + cycle).
    cycle: f32,
    /// True when this frame renders through the scroller, including the
    /// first overflowing frame at offset 0.
    active: bool,
};

pub const Scroller = struct {
    /// `enabled` is the config enable bit; the scroller owns overflow and
    /// hysteresis.
    offsetFor: *const fn (win: u32, title: []const u8, text_w: u16, avail_w: u16, enabled: bool, speed_px_s: u16, gap_px: u16, now_ms: i64) Scroll,
    /// Rebase the motion clock at the next `offsetFor` so a hidden gap does
    /// not teleport the marquee.
    pivot: *const fn () void,
    /// Next frame deadline in ms at refresh rate `hz`, or -1 when idle.
    pollDeadlineMs: *const fn (now_ms: i64, hz: f64) i32,
    /// Stop motion immediately until a draw re-activates it.
    retire: *const fn () void,
};

pub const Binding = Scroller;
const subs = @import("bar.title_subs").subs;
comptime {
    if (subs.len > 1) @compileError("title: at most one Scroller addon");
}
const scroller: ?Scroller = if (subs.len != 0) subs[0] else null;

pub const has_scroller = scroller != null;

fn noPivot() void {}
const pivot: *const fn () void = if (scroller) |s| s.pivot else noPivot;

fn retireScroller() void {
    if (scroller) |s| s.retire();
    g.scroll_active = false;
}

fn resetLifecycle() void {
    g.overlay_was_active = false;
    retireScroller();
}

const overlay: ?contract.BarOverlay = blk: {
    for (segmod.all()) |seg| {
        if (seg.overlay) |o| break :blk o;
    }
    break :blk null;
};

fn overlayActive() bool {
    return if (overlay) |o| o.is_active() else false;
}

const SegmentGeometry = struct {
    seg_x: u16,
    seg_w: u16,
    text_x: u16,
    avail_w: u16,
};

const title_lead_px: u16 = 4;

pub const TitleCell = struct {
    window: u32,
    title: []const u8,
    minimized: bool,
    focused: bool,
};

fn isFocused(focused: ?u32, win: u32) bool {
    return focused != null and focused.? == win;
}

pub fn singleCell(snapshot: vocab.TitleSnapshot) ?TitleCell {
    if (snapshot.entries.len == 0) return null;
    const entry = snapshot.entries[0];
    return .{
        .window = entry.window,
        .title = entry.title,
        .minimized = snapshot.minimized_set.contains(entry.window),
        .focused = isFocused(snapshot.focused_window, entry.window),
    };
}

/// Shared body of all title draw entry points.
fn drawInner(
    ctx: vocab.TitleRenderContext,
    snapshot: vocab.TitleSnapshot,
) u16 {
    const end_x = ctx.start_x + ctx.width;
    if (ctx.width == 0 or snapshot.entries.len == 0) {
        retireScroller();
        return end_x;
    }
    // Detection writes global state; boot primes the hz memo instead.
    const padding = ctx.config.scaledSegmentPadding(ctx.height);
    const baseline_y = ctx.dc.baselineY(ctx.height);
    if (snapshot.entries.len == 1)
        drawSingleWindow(ctx, snapshot, padding, baseline_y)
    else
        drawSegmentedTitles(ctx, snapshot, padding, baseline_y);
    return end_x;
}

fn drawSingleWindow(
    ctx: vocab.TitleRenderContext,
    snapshot: vocab.TitleSnapshot,
    padding: u16,
    baseline_y: u16,
) void {
    const cell = singleCell(snapshot) orelse {
        retireScroller();
        return;
    };
    if (!drawTitleCell(ctx, baseline_y, padding, ctx.start_x, ctx.width, cell))
        retireScroller();
}

/// Paints one cell's background and title text; minimized cells never scroll.
/// Returns whether this cell is focused.
fn drawTitleCell(
    ctx: vocab.TitleRenderContext,
    baseline_y: u16,
    padding: u16,
    seg_x: u16,
    seg_w: u16,
    cell: TitleCell,
) bool {
    const accent = accentFor(ctx.config, cell.focused, cell.minimized, ctx.config.title_unfocused_accent);
    if (seg_w > 0)
        ctx.dc.paintSegmentBg(ctx.config, seg_x, 0, seg_w, ctx.height, accent);

    const text_geom = titleTextGeom(padding, seg_x, seg_w);
    if (seg_w == 0 or cell.title.len == 0 or text_geom.avail_w == 0) {
        if (cell.focused) retireScroller();
        return cell.focused;
    }

    const scroll_enabled = cell.focused and !cell.minimized;
    if (cell.focused and !scroll_enabled) retireScroller();
    const text_fg = if (cell.focused) ctx.config.selected_fg else ctx.config.fg;
    drawFittedTitle(ctx, baseline_y, text_geom, cell.window, cell.title, text_fg, scroll_enabled);
    return cell.focused;
}

/// Draws the focused title: marquee if enabled, ellipsis if overflowing, plain
/// text if it fits.
fn drawFittedTitle(
    ctx: vocab.TitleRenderContext,
    baseline_y: u16,
    sg: SegmentGeometry,
    window: u32,
    title: []const u8,
    text_fg: types.Color,
    scroll_enabled: bool,
) void {
    const text_w = ctx.dc.measureTextWidth(title);
    const now = core.monotonicMs();

    // The scroller tracks one cell per frame and owns overflow hysteresis.
    if (scroll_enabled) {
        if (scroller) |s| {
            const scroll = s.offsetFor(
                window,
                title,
                text_w,
                sg.avail_w,
                ctx.config.carousel_enabled,
                ctx.config.carousel_speed_px_s,
                ctx.config.carousel_gap_px,
                now,
            );
            g.scroll_active = scroll.active;
            if (scroll.active) {
                const x0: f64 = @as(f64, @floatFromInt(sg.text_x)) - scroll.off;
                ctx.dc.drawTextScrolled(
                    sg.seg_x,
                    sg.seg_w,
                    baseline_y,
                    .{ x0, x0 + scroll.cycle },
                    title,
                    text_fg,
                );
                return;
            }
        } else {
            g.scroll_active = false;
        }
    }

    if (text_w <= sg.avail_w)
        ctx.dc.drawText(sg.text_x, baseline_y, title, text_fg)
    else
        ctx.dc.drawTextEllipsis(sg.text_x, baseline_y, title, sg.avail_w, text_fg);
}

inline fn accentFor(
    config: *const bar_config.Config,
    is_focused: bool,
    is_minimized: bool,
    unfocused_fallback: types.Color,
) types.Color {
    return if (is_focused)
        config.title_accent_color
    else if (is_minimized)
        config.title_minimized_accent
    else
        unfocused_fallback;
}

fn titleTextGeom(padding: u16, seg_x: u16, seg_w: u16) SegmentGeometry {
    return .{
        .seg_x = seg_x,
        .seg_w = seg_w,
        .text_x = seg_x +| padding +| title_lead_px,
        .avail_w = seg_w -| padding *| 2 -| title_lead_px,
    };
}

fn drawSegmentedTitles(
    ctx: vocab.TitleRenderContext,
    snapshot: vocab.TitleSnapshot,
    padding: u16,
    baseline_y: u16,
) void {
    var scratch: geom.GatherScratch = .{};
    const sorted = scratch.gather(snapshot) orelse {
        retireScroller();
        return;
    };

    const window_count: u32 = @intCast(sorted.len);
    var focused_handled = false;
    for (sorted, 0..) |info, i| {
        const bounds = geom.segmentBounds(ctx.width, i, window_count);
        if (bounds.w == 0) continue;
        const cell: TitleCell = .{
            .window = info.window,
            .title = info.title,
            .minimized = info.minimized,
            .focused = isFocused(snapshot.focused_window, info.window),
        };
        if (drawTitleCell(ctx, baseline_y, padding, ctx.start_x + bounds.x, bounds.w, cell))
            focused_handled = true;
    }
    if (!focused_handled) retireScroller();
}

// Segment hooks

/// Owner state for the title segment: `overlay_was_active` latches
/// the last draw handing the slot to the prompt overlay so its close can be
/// noticed (resuming without a pivot would teleport the marquee).
/// `scroll_active` is the last drawn frame's scroll-active bit, gated on a
/// draw having observed an active marquee; needsRepaint and pollTimeout both
/// require it, and lifecycle resets clear it so a removed/zero-width title
/// cannot leave a refresh-rate wake loop.
const TitleState = struct {
    overlay_was_active: bool = false,
    scroll_active: bool = false,
};
var g: TitleState = .{};

fn drawHook(ctx: *contract.DrawCtx, x: u16) !contract.Painted {
    if (overlay) |o| if (o.is_active()) {
        g.overlay_was_active = true;
        // The overlay returns advanced x, not a width report: it covers
        // the whole slot, so the span is the reserved width by construction.
        // The title declares no `onPainted` -- its reservation is
        // `title_min_width` -- so nothing is forwarded on its behalf.
        return contract.Painted.span(x, try o.draw(ctx, x));
    };
    // Overlay just closed after at least one overlay frame: pivot the scroller's
    // elapsed-time base so motion continues from the last shown offset.
    if (g.overlay_was_active) {
        g.overlay_was_active = false;
        pivot();
    }
    const c = segmod.castDraw(ctx);
    return contract.Painted.span(x, drawInner(c.titleRenderContext(x, c.width), c.titleSnapshot()));
}

fn onClickHook(ctx: *const contract.ClickCtx) bool {
    // An open overlay owns the slot: it swallows the click rather than
    // acting on the window underneath it.
    if (overlayActive()) return true;
    if (ctx.is_right) {
        if (overlay) |o| o.toggle();
    } else {
        // `state` and `title_click` travel together: the trampoline needs
        // the same bar state this hook was handed.
        ctx.title_click(ctx.state, ctx.offset);
    }
    return true;
}

fn naturalWidthHook(_: *const contract.Frame, _: u16) u16 {
    return segmod.title_min_width;
}

fn pollTimeoutMsHook() i32 {
    // The prompt overlay covers the whole title slot while open, so no
    // scroller is visible; contribute no wakeup instead of leaving it
    // polling hidden pixels. The next visible draw re-arms motion via
    // offsetFor. The title owns this decision.
    if (overlayActive()) return -1;
    // Only a frame that actually drew an active marquee arms a deadline: a
    // title removed from the layout never consumes a stale carousel state.
    if (!g.scroll_active) return -1;
    if (scroller) |s| return s.pollDeadlineMs(core.monotonicMs(), hz.detectedHz());
    return -1;
}

/// Repaint query for the bar's uniform frame loop. While the carousel is
/// actively scrolling, motion only advances while the title draw runs, so
/// the bar must repaint this segment on every submission even when change
/// detection marks nothing dirty. While the prompt overlay covers the slot,
/// the marquee is hidden and the overlay's pending repaints are forwarded
/// instead: the bar repaints just this slot, not a whole-bar redraw.
fn needsRepaintHook() bool {
    if (overlay) |o| if (o.is_active()) return o.needsRepaint();
    return g.scroll_active;
}

/// This module's bar-segment contribution (registry binding).
pub const module = segmod.module(
    "title",
    drawHook,
    null,
    .{
        .mode = .self_measured,
        .center_slot = true,
        .dirty_sources = .{ .focus = true, .frame = true },
        .needsRepaint = needsRepaintHook,
        .pollTimeoutMs = pollTimeoutMsHook,
        .natural_width = naturalWidthHook,
        .on_click = onClickHook,
        // On show: a marquee scrolling when the bar hid resumes from its
        // last shown offset rather than catching the hidden gap in one frame.
        .onBarShown = pivot,
        // Creation/reload retires the scroller and clears the draw-observed
        // gate so a removed title cannot leave a poll wake loop running.
        .invalidate = resetLifecycle,
        .invalidateReloadCaches = resetLifecycle,
    },
);
