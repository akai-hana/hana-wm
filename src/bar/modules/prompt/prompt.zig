//! Command prompt: a title-slot overlay with a bounded line editor, ghost-text completion, command history, and vim-mode addons.

const std = @import("std");

const core = @import("core");
const xcb = core.xcb;
const log = std.log.scoped(.prompt);

const types = @import("types");
const contract = @import("bar.contract");
const bar_config = @import("bar.config");
const drawing = @import("drawing");

const masks = @import("masks");
const segmod = @import("segment");
const completion = @import("completion");

// The vim engine is a prompt addon: its lifecycle rides the generated
// `bar.prompt_subs` registry, so this module never names it; dropping vim.zig
// just shortens `subs`.
pub const Addon = struct { register: *const fn () void, init: *const fn (std.mem.Allocator, usize) anyerror!void, deinit: *const fn (std.mem.Allocator) void };

pub const Binding = Addon;
pub const subs = @import("bar.prompt_subs").subs;

// ---------------------------------------------------------------------------
// Line editor
// ---------------------------------------------------------------------------

pub const XK = core.XK;
const xk_back_space = @backingInt(XK.BackSpace);
pub const xk_return = @backingInt(XK.Return);
pub const xk_escape = @backingInt(XK.Escape);
const xk_delete = @backingInt(XK.Delete);
pub const xk_left = @backingInt(XK.Left);
pub const xk_right = @backingInt(XK.Right);
pub const xk_home = @backingInt(XK.Home);
pub const xk_end = @backingInt(XK.End);

pub const default_max_input: usize = 256;

pub const Action = enum { none, deactivate, spawn };

pub const Mode = enum(u2) {
    insert = 0,
    normal = 1,

    pub fn label(self: Mode) []const u8 {
        return g.handlers.mode_label(self);
    }

    pub fn hintWidth(self: Mode, dc: *drawing.DrawContext, cache: *?u16) u16 {
        const text = self.label();
        if (text.len == 0) {
            // Never memoise "no hint": a label installed later must be measured.
            cache.* = null;
            return 0;
        }
        return measureCached(cache, dc, text);
    }
};

pub const EditorState = struct {
    allocator: std.mem.Allocator = undefined,
    max_input: usize = 0,
    buf: []u8 = &.{},
    len: usize = 0,
    cursor: usize = 0,
    mode: Mode = .insert,

    pub fn init(allocator: std.mem.Allocator, max_input: usize) !EditorState {
        return .{ .allocator = allocator, .max_input = max_input, .buf = try allocator.alloc(u8, max_input) };
    }
    pub fn reset(es: *EditorState) void {
        es.* = .{ .allocator = es.allocator, .max_input = es.max_input, .buf = es.buf };
    }
    pub fn deinit(es: *EditorState) void {
        es.allocator.free(es.buf);
        es.* = .{};
    }
};

fn onDeactivate(_: *EditorState) void {}

pub fn insertSlice(es: *EditorState, slice: []const u8) void {
    if (es.max_input == 0 or es.len + 1 >= es.max_input) return;
    const n = @min(slice.len, es.max_input - 1 - es.len);
    if (n == 0) return;
    if (es.cursor < es.len) std.mem.copyBackwards(u8, es.buf[es.cursor + n .. es.len + n], es.buf[es.cursor..es.len]);
    @memcpy(es.buf[es.cursor .. es.cursor + n], slice[0..n]);
    es.len += n;
    es.cursor += n;
}

pub fn deleteRange(es: *EditorState, from: usize, to: usize) void {
    if (from >= to or to > es.len) return;
    const n = to - from;
    std.mem.copyForwards(u8, es.buf[from .. es.len - n], es.buf[to..es.len]);
    es.len -= n;
    es.cursor = from;
    if (es.mode == .normal and es.len > 0 and es.cursor >= es.len)
        es.cursor = es.len - 1;
}

pub fn overwriteAt(es: *EditorState, pos: usize, bytes: []const u8) void {
    if (pos >= es.len) return;
    const n = @min(bytes.len, es.len - pos);
    if (n == 0) return;
    @memcpy(es.buf[pos..][0..n], bytes[0..n]);
}

pub inline fn isPrintableAscii(sym: xcb.xcb_keysym_t) bool {
    return sym >= 0x20 and sym <= 0x7e;
}

inline fn isContinuationByte(b: u8) bool {
    return b & 0xC0 == 0x80;
}

pub fn boundaryFloor(text: []const u8, i: usize) usize {
    var j = @min(i, text.len);
    while (j > 0 and j < text.len and isContinuationByte(text[j])) j -= 1;
    return j;
}

pub fn boundaryCeil(text: []const u8, i: usize) usize {
    var j = @min(i, text.len);
    while (j < text.len and isContinuationByte(text[j])) j += 1;
    return j;
}

pub fn codepointEnd(text: []const u8, start: usize) usize {
    if (start >= text.len) return text.len;
    const n = std.unicode.utf8ByteSequenceLength(text[start]) catch 1;
    return @min(start + n, text.len);
}

fn deleteWordBack(es: *EditorState) void {
    if (es.cursor == 0) return;
    var start = es.cursor;
    while (start > 0 and es.buf[start - 1] == ' ') start -= 1;
    while (start > 0 and es.buf[start - 1] != ' ') start -= 1;
    while (start > 0 and es.buf[start - 1] == ' ') start -= 1;
    if (start == es.cursor) return;
    std.mem.copyForwards(u8, es.buf[start .. es.len - (es.cursor - start)], es.buf[es.cursor..es.len]);
    es.len -= es.cursor - start;
    es.cursor = start;
}

fn clearToEnd(es: *EditorState, from: usize) void {
    es.len = from;
    es.cursor = @min(es.cursor, es.len);
}

fn backspace(es: *EditorState) void {
    if (es.cursor == 0) return;
    std.mem.copyForwards(u8, es.buf[es.cursor - 1 .. es.len - 1], es.buf[es.cursor..es.len]);
    es.cursor -= 1;
    es.len -= 1;
}

pub fn handleCtrl(es: *EditorState, sym: xcb.xcb_keysym_t) Action {
    switch (sym) {
        'c' => return .deactivate,
        'a' => es.cursor = 0,
        'e' => es.cursor = es.len,
        'u' => deleteRange(es, 0, es.cursor),
        'k' => clearToEnd(es, es.cursor),
        'w' => deleteWordBack(es),
        'h' => backspace(es),
        else => {},
    }
    return .none;
}

pub fn handleInsertBasic(es: *EditorState, sym: xcb.xcb_keysym_t) Action {
    return if (sym == xk_escape) .deactivate else insertChar(es, sym);
}

pub fn insertChar(es: *EditorState, sym: xcb.xcb_keysym_t) Action {
    switch (sym) {
        xk_return => return .spawn,
        xk_back_space => backspace(es),
        xk_delete => if (es.cursor < es.len) {
            std.mem.copyForwards(u8, es.buf[es.cursor .. es.len - 1], es.buf[es.cursor + 1 .. es.len]);
            es.len -= 1;
        },
        xk_left => {
            if (es.cursor > 0) es.cursor -= 1;
        },
        xk_right => {
            if (es.cursor < es.len) es.cursor += 1;
        },
        xk_home => es.cursor = 0,
        xk_end => es.cursor = es.len,
        else => if (isPrintableAscii(sym)) {
            const ch: u8 = @truncate(sym);
            insertSlice(es, &[1]u8{ch});
        },
    }
    return .none;
}

pub const Handlers = struct { handle_insert: *const fn (*EditorState, xcb.xcb_keysym_t) Action = handleInsertBasic, handle_normal: *const fn (*EditorState, xcb.xcb_keysym_t) Action = struct {
    fn f(_: *EditorState, _: xcb.xcb_keysym_t) Action {
        return .none;
    }
}.f, handle_ctrl: *const fn (*EditorState, xcb.xcb_keysym_t) Action = handleCtrl, on_deactivate: *const fn (*EditorState) void = onDeactivate, mode_label: *const fn (Mode) []const u8 = struct {
    fn f(_: Mode) []const u8 {
        return "";
    }
}.f };

pub fn registerHandlers(h: Handlers) void {
    g.handlers = h;
    g.addon_active = true;
}

fn measureCached(cache: *?u16, dc: *drawing.DrawContext, text: []const u8) u16 {
    return cache.* orelse blk: {
        const w = dc.measureTextWidth(text);
        cache.* = w;
        break :blk w;
    };
}

// Completion re-exports: the pure token split and history match are pinned by
// completion_test.zig through the package core.
pub const wordAtCursor = completion.wordAtCursor;
pub const historyCompletion = completion.historyCompletion;
pub const CompletionSource = completion.CompletionSource;

// ---------------------------------------------------------------------------
// Renderer
// ---------------------------------------------------------------------------

// Minimum block-cursor width, so it stays visible on narrow glyphs.
const min_cursor_px: u16 = 8;
const num_modes = @typeInfo(Mode).@"enum".field_names.len;

const cursor_width: u16 = 1;
const cursor_v_pad: u16 = 2;
const pill_ink_gap_px: u16 = 2;

const View = struct {
    cached_prompt_w: ?u16 = null,
    cached_mode_w: [num_modes]?u16 = @splat(null),

    is_blink_visible: bool = true,

    // Caret geometry, dropped by invalidateReloadCaches (font/height changes).
    cached_caret_top: ?u16 = null,
    cached_caret_h: ?u16 = null,

    // Scoped repaint request: unlike `redraw_pending` (full-bar redraw), a caret
    // toggle only asks the title slot to repaint.
    blink_repaint: bool = false,

    // Layout cache: pre-caret width, caret width and scroll offset, recomputed
    // only when dirty so blink ticks redraw an identical frame without ~20
    // Pango shape passes.
    cached_pre_w: u16 = 0,
    cached_caret_w: u16 = 0,
    cached_scroll_x: u16 = 0,
    cached_height: u16 = 0,
    layout_dirty: bool = true,
};

fn invalidateReloadCaches() void {
    g.view = .{};
}

const WidthRel = enum { ge, gt };

fn measureBound(dc: *drawing.DrawContext, text: []const u8, t: u16, comptime rel: WidthRel) usize {
    var lo: usize = 0;
    var hi: usize = text.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const probe = boundaryFloor(text, mid);
        const w = dc.measureTextWidth(text[0..probe]);
        const past = if (rel == .ge) w >= t else w > t;
        if (!past) lo = mid + 1 else hi = mid;
    }
    return boundaryFloor(text, lo);
}

inline fn prevBoundary(text: []const u8, i: usize) usize {
    return if (i == 0) 0 else boundaryFloor(text, i - 1);
}

inline fn clipOrigin(px: i32, w: u32, tl: i32, se: i32) ?i32 {
    if (px + @as(i32, @intCast(w)) <= tl or px >= se) return null;
    return @max(px, tl);
}

inline fn drawScrollSpan(comptime post: bool, dc: *drawing.DrawContext, px: *i32, text_left_x: u16, scroll_end_x: u16, baseline: u16, text: []const u8, text_w: ?u16, color: types.Color) !void {
    if (post) {
        if (text.len == 0 or px.* >= @as(i32, scroll_end_x)) return;
        const draw_x: u16 = @intCast(@max(px.*, @as(i32, text_left_x)));
        const remaining: u16 = scroll_end_x -| draw_x;
        if (remaining > 0)
            dc.drawTextEllipsis(draw_x, baseline, text, remaining, color);
        return;
    }
    const w = text_w orelse dc.measureTextWidth(text);
    defer px.* += @intCast(w);
    if (w == 0) return;

    const tl: i32 = text_left_x;
    const se: i32 = scroll_end_x;
    const origin = clipOrigin(px.*, w, tl, se) orelse return;

    // Skip the prefix that lies off-screen to the left.
    const start: usize = if (px.* < tl) measureBound(dc, text, @intCast(tl - px.*), .ge) else 0;

    const draw_x: u16 = @intCast(origin);
    const available: u16 = @intCast(se - origin);

    const suffix = text[start..];
    if (start == 0 and w <= available) {
        dc.drawText(draw_x, baseline, text, color);
        return;
    }
    const sb = measureBound(dc, suffix, available, .gt);
    // `sb == suffix.len` is ambiguous: lower-bound only probes proper prefixes,
    // so it means either the whole suffix fits or only the final codepoint
    // overflows. Measure the full suffix rather than drawing an overflowing tail.
    const end: usize = if (sb < suffix.len)
        prevBoundary(suffix, sb)
    else if (start == 0 or dc.measureTextWidth(suffix) > available)
        prevBoundary(suffix, suffix.len)
    else
        suffix.len;
    if (end > 0)
        dc.drawText(draw_x, baseline, suffix[0..end], color);
}

const CursorStyle = struct { text_left_x: u16, scroll_end_x: u16, baseline: u16, height: u16, accent: types.Color, bg: types.Color };

inline fn drawBlockCursor(dc: *drawing.DrawContext, px: *i32, style: CursorStyle, buf: []const u8, lo: usize, hi: usize, text_w: ?u16) void {
    const block_text = if (hi > lo) buf[lo..hi] else " ";
    const block_w = @max(text_w orelse dc.measureTextWidth(block_text), min_cursor_px);

    if (clipOrigin(px.*, block_w, style.text_left_x, style.scroll_end_x)) |origin| {
        const draw_x: u16 = @intCast(origin);
        const vis_w: u16 = @intCast(@min(@as(i32, block_w), @as(i32, style.scroll_end_x) - px.*));
        if (vis_w > 0) {
            dc.fillRect(draw_x, cursor_v_pad, vis_w, style.height -| cursor_v_pad * 2, style.accent);
            if (hi > lo)
                dc.drawText(draw_x, style.baseline, block_text, style.bg);
        }
    }
    px.* += @intCast(block_w);
}

fn ensureCaretGeom(dc: *drawing.DrawContext, height: u16) void {
    if (g.view.cached_caret_top == null) {
        const asc, const desc = dc.metrics();
        const font_h: u16 = @intCast(@max(0, @as(i32, asc) + @as(i32, desc)));
        const asc_u: u16 = @intCast(@max(0, @as(i32, asc)));
        g.view.cached_caret_top = dc.baselineY(height) -| asc_u;
        g.view.cached_caret_h = @min(font_h, height);
    }
}

fn promptWidth(dc: *drawing.DrawContext, prompt: []const u8) u16 {
    return measureCached(&g.view.cached_prompt_w, dc, prompt);
}

fn refreshLayoutCache(dc: *drawing.DrawContext, height: u16, prompt: []const u8, prompt_w: u16, vim_state: *const EditorState, pre_cur_text: []const u8, max_scroll_px: u16) void {
    if (!g.view.layout_dirty and height == g.view.cached_height) return;

    if (g.view.layout_dirty) g.view.cached_pre_w = dc.measureTextWidth(pre_cur_text);
    // When only the height changed, text and cursor are unchanged: cached_pre_w
    // stays valid.
    g.view.cached_caret_w = if (vim_state.mode == .insert)
        cursor_width
    else blk: {
        const content = vim_state.buf[0..vim_state.len];
        const cur = @min(vim_state.cursor, vim_state.len);
        const lo = boundaryFloor(content, cur);
        const hi = codepointEnd(content, lo);
        const text = if (hi > lo) content[lo..hi] else " ";
        break :blk @max(dc.measureTextWidth(text), min_cursor_px);
    };

    var scroll_x: u16 = 0;
    const cursor_right = prompt_w +| g.view.cached_pre_w +| g.view.cached_caret_w;
    if (cursor_right > max_scroll_px) {
        const min_scroll: u16 = cursor_right -| max_scroll_px;
        // Snap the scroll offset to a character boundary: otherwise a character
        // starting past text_left_x in virtual space leaves a phantom gap.
        if (min_scroll <= prompt_w) {
            const idx = measureBound(dc, prompt, min_scroll, .ge);
            scroll_x = dc.measureTextWidth(prompt[0..idx]);
        } else {
            const min_in_pre: u16 = min_scroll - prompt_w;
            const idx = measureBound(dc, pre_cur_text, min_in_pre, .ge);
            scroll_x = prompt_w + dc.measureTextWidth(pre_cur_text[0..idx]);
        }
    }
    g.view.cached_scroll_x = scroll_x;
    g.view.cached_height = height;
    g.view.layout_dirty = false;
}

fn drawPill(dc: *drawing.DrawContext, height: u16, baseline: u16, text_left_x: u16, text_end_x: u16, vim_state: *const EditorState, accent: types.Color) ?u16 {
    const pill_h_pad: u16 = 6;
    const white = types.Color.rgba(0xFFFFFFFF);

    const mode_idx: usize = @backingInt(vim_state.mode);
    const mode_w: u16 = if (g.addon_active)
        vim_state.mode.hintWidth(dc, &g.view.cached_mode_w[mode_idx])
    else
        0;
    const mode_label = if (g.addon_active) vim_state.mode.label() else "";

    const show_pill = mode_w > 0;
    const pill_w: u16 = mode_w +| pill_h_pad *| 2;
    // Compare against the available text span, not the slot's absolute right
    // edge: an offset/right-anchored slot can be narrower than the pill.
    const pill_fits = text_end_x -| text_left_x > pill_w;

    // Reserve the pill width; when the label cannot fit we drop the pill but
    // still give the text the whole region (blanking the prompt hides typing).
    const scroll_end_x: u16 = if (show_pill and pill_fits)
        text_end_x - pill_w
    else
        text_end_x;
    if (text_left_x >= scroll_end_x) return null;

    if (show_pill and pill_fits) {
        const pill_x: u16 = text_end_x - pill_w;
        dc.fillRect(pill_x, cursor_v_pad, pill_w, height -| cursor_v_pad * 2, accent);
        dc.drawText(pill_x + pill_h_pad, baseline, mode_label, white);
    }

    return scroll_end_x;
}

fn drawInsertMode(dc: *drawing.DrawContext, baseline: u16, text_left_x: u16, scroll_end_x: u16, post_clip_end_x: u16, px: *i32, vim_state: *const EditorState, accent: types.Color) !void {
    const caret_top = g.view.cached_caret_top.?;
    const caret_h = g.view.cached_caret_h.?;
    if (g.view.is_blink_visible and px.* >= @as(i32, text_left_x) and px.* < @as(i32, scroll_end_x)) dc.fillRect(@intCast(px.*), caret_top, cursor_width, caret_h, accent);

    const ghost = completion.ghost();
    if (ghost.len > 0 and vim_state.cursor == vim_state.len)
        try drawScrollSpan(true, dc, px, text_left_x, post_clip_end_x, baseline, ghost, null, accent);
}

fn drawNormalMode(dc: *drawing.DrawContext, height: u16, baseline: u16, text_left_x: u16, scroll_end_x: u16, px: *i32, vim_state: *const EditorState, accent: types.Color, bg: types.Color) !void {
    const content = vim_state.buf[0..vim_state.len];
    const cur = @min(vim_state.cursor, vim_state.len);
    const lo = boundaryFloor(content, cur);
    const hi = codepointEnd(content, lo);

    const style: CursorStyle = .{ .text_left_x = text_left_x, .scroll_end_x = scroll_end_x, .baseline = baseline, .height = height, .accent = accent, .bg = bg };
    drawBlockCursor(dc, px, style, vim_state.buf, lo, hi, g.view.cached_caret_w);
}

fn drawActive(
    dc: *drawing.DrawContext,
    // By pointer: this per-frame draw only reads config.
    config: *const bar_config.Config,
    height: u16,
    start_x: u16,
    width: u16,
    vim_state: *const EditorState,
) !u16 {
    const end_x = start_x + width;
    const pad = config.scaledSegmentPadding(height);
    const accent = config.runPromptColor();
    const bg = config.runBg();
    const fg = config.runFg();
    const prompt = config.run_prompt orelse types.default_run_prompt;

    dc.paintSegmentBg(config, start_x, 0, width, height, bg);

    const baseline = dc.baselineY(height);
    const text_left_x = start_x + pad;
    const text_end_x = end_x -| pad;
    if (text_left_x >= text_end_x) return end_x;

    ensureCaretGeom(dc, height);

    const scroll_end_x = drawPill(dc, height, baseline, text_left_x, text_end_x, vim_state, accent) orelse
        return end_x;
    const post_clip_end_x = scroll_end_x -| pill_ink_gap_px;

    const max_scroll_px: u16 = scroll_end_x - text_left_x;
    const prompt_w = promptWidth(dc, prompt);

    // Slices are snapped to UTF-8 boundaries so a mid-codepoint cursor never
    // hands Pango invalid bytes.
    const content = vim_state.buf[0..vim_state.len];
    const cursor = @min(vim_state.cursor, vim_state.len);
    const pre_end = boundaryFloor(content, cursor);
    const pre_cur_text = content[0..pre_end];
    refreshLayoutCache(dc, height, prompt, prompt_w, vim_state, pre_cur_text, max_scroll_px);

    var px: i32 = @as(i32, text_left_x) - @as(i32, g.view.cached_scroll_x);
    try drawScrollSpan(false, dc, &px, text_left_x, scroll_end_x, baseline, prompt, prompt_w, accent);

    // Pre-cursor span is identical in both modes; only the caret differs.
    if (pre_cur_text.len > 0)
        try drawScrollSpan(false, dc, &px, text_left_x, scroll_end_x, baseline, pre_cur_text, g.view.cached_pre_w, fg);

    switch (vim_state.mode) {
        .insert => try drawInsertMode(dc, baseline, text_left_x, scroll_end_x, post_clip_end_x, &px, vim_state, accent),
        else => try drawNormalMode(dc, height, baseline, text_left_x, scroll_end_x, &px, vim_state, accent, bg),
    }

    const post_start = if (vim_state.mode == .insert)
        boundaryCeil(content, cursor)
    else
        codepointEnd(content, pre_end);
    try drawScrollSpan(true, dc, &px, text_left_x, post_clip_end_x, baseline, content[post_start..], null, fg);

    // No blitRegion here: the prompt draws as a segment inside performDraw,
    // whose end-of-batch queueBlit copies the whole frame. A mid-frame copy
    // would duplicate it and snapshot stale neighbors.
    return end_x;
}

// ---------------------------------------------------------------------------
// Prompt runtime
// ---------------------------------------------------------------------------

const cursor_blink_ms: u64 = 300;

const State = struct {
    is_active: bool = false,
    vim_state: EditorState = .{},
    allocator: std.mem.Allocator = undefined,
    bar_handlers: ?*const segmod.BarHandlers = null,
    redraw_pending: bool = false,
    view: View = .{},
    addon_active: bool = false,
    handlers: Handlers = .{},
};

var g: State = .{};

fn isActive() bool {
    return g.is_active;
}

fn blinkPollTimeoutMs() i32 {
    if (!g.is_active or g.vim_state.mode != .insert) return -1;
    return cursor_blink_ms;
}

fn blinkTick() void {
    if (!g.is_active or g.vim_state.mode != .insert) return;
    g.view.is_blink_visible = !g.view.is_blink_visible;
    g.view.blink_repaint = true;
}

fn overlayNeedsRepaint() bool {
    return g.view.blink_repaint;
}

fn consumeRedrawRequest() bool {
    const pending = g.redraw_pending;
    g.redraw_pending = false;
    return pending;
}

fn init(allocator: std.mem.Allocator, conn: *const contract.Connection, bar_handlers: ?*const segmod.BarHandlers) !void {
    // The keysym is resolved by the core XKB state before reaching the prompt.
    _ = conn;
    if (g.vim_state.buf.len != 0) return; // already initialised
    // A disabled->enabled cycle never runs applyReload's cache invalidation.
    invalidateReloadCaches();
    g.bar_handlers = bar_handlers;
    g.allocator = allocator;
    g.vim_state = try EditorState.init(allocator, default_max_input);
    // A failed addon init must leave no half-built prompt behind, or the
    // "already initialised" return would skip the addon on the next attempt
    // and leak the editor allocation.
    errdefer deinit(allocator);
    inline for (subs) |s| {
        s.register();
        try s.init(allocator, default_max_input);
    }
}

fn deinit(allocator: std.mem.Allocator) void {
    // A disabled reload tears the bar down while the prompt may still be
    // active: exit normally first so the keyboard grab is dropped.
    if (g.is_active) deactivate();
    inline for (subs) |s| s.deinit(allocator);
    if (g.vim_state.buf.len != 0) g.vim_state.deinit();
    g = .{};
    invalidateReloadCaches();
}

fn toggle() void {
    if (g.is_active) deactivate() else activate();
}

fn closeWindowOrPromptUnderCursor() bool {
    const cs = core.getState();
    const ptr_cookie = xcb.xcb_query_pointer(cs.conn, cs.root);
    const ptr_reply = xcb.xcb_query_pointer_reply(cs.conn, ptr_cookie, null);
    defer if (ptr_reply) |r| std.c.free(r);

    const child: u32 = if (ptr_reply) |r| r.*.child else 0;

    if (g.bar_handlers) |h| if (h.isBarWindow(child)) {
        deactivate();
        return true;
    };
    return child == 0 or child == cs.root;
}

fn handlePromptKeypress(event: *const contract.KeyPress, bound_action: ?*const types.Action) bool {
    if (!g.is_active) return false;

    // With Super held and a WM action bound, let the normal dispatcher run so
    // WM operations don't cancel the prompt.
    if (bound_action) |action| {
        if (action.* == .close_window) return closeWindowOrPromptUnderCursor();
        if (event.state & xcb.XCB_MOD_MASK_4 != 0)
            return false;
    }
    return handleKeyPress(event);
}

fn handleKeyPress(event: *const contract.KeyPress) bool {
    const sym = event.keysym;

    const ctrl_held = event.state & xcb.XCB_MOD_MASK_CONTROL != 0;

    // Drop bare modifier key events: XCB delivers one for every key, and
    // reaching handleNormal would clear a pending operator/count (so d$, d^
    // silently became cursor moves). Modifier keysyms occupy 0xFFE1-0xFFEE.
    if (masks.isModifierKeysym(sym)) return true;

    // Route EVERY Ctrl key through the mode handler: otherwise Ctrl-C is
    // swallowed by the `.none` fallback and can't cancel the prompt. XKB applies
    // Caps Lock to letter keysyms, so fold them back to lowercase.
    if (ctrl_held) {
        const ctrl_sym: xcb.xcb_keysym_t = if (sym >= 'A' and sym <= 'Z') sym + ('a' - 'A') else sym;
        const action = g.handlers.handle_ctrl(&g.vim_state, ctrl_sym);
        return finishKeyPress(action, false);
    }

    // Tab: accept the ghost completion.
    if (sym == @backingInt(XK.Tab) and g.vim_state.mode == .insert) return acceptGhost();

    // No installed handler means no modal engine: insert mode falls back to the
    // basic editor.
    const action = if (!g.addon_active and g.vim_state.mode == .insert)
        handleInsertBasic(&g.vim_state, sym)
    else switch (g.vim_state.mode) {
        .insert => g.handlers.handle_insert(&g.vim_state, sym),
        .normal => g.handlers.handle_normal(&g.vim_state, sym),
    };
    return finishKeyPress(action, true);
}

fn finishKeyPress(action: Action, refresh_blink: bool) bool {
    handleAction(action);
    completion.updateGhost(g.vim_state.mode == .insert, g.vim_state.buf[0..g.vim_state.len], g.vim_state.cursor);
    if (refresh_blink) g.view.is_blink_visible = true;
    g.view.layout_dirty = true;
    g.redraw_pending = true;
    return true;
}

fn acceptGhost() bool {
    const ghost = completion.ghost();
    const room = g.vim_state.max_input -| 1 -| g.vim_state.len;
    const n_ghost: usize = if (ghost.len > 0 and g.vim_state.cursor == g.vim_state.len)
        boundaryFloor(ghost, @min(ghost.len, room))
    else
        0;
    if (n_ghost > 0) insertSlice(&g.vim_state, ghost[0..n_ghost]);
    return finishKeyPress(.none, true);
}

fn draw(ctx: *segmod.DrawCtx, x: u16) !u16 {
    // Clearing before the draw means a draw error still consumes the request,
    // so a failing overlay can't re-request forever.
    g.view.blink_repaint = false;
    return drawActive(ctx.dc, ctx.config, ctx.height, x, ctx.width, &g.vim_state);
}

fn handleAction(action: Action) void {
    switch (action) {
        .none => {},
        .deactivate => deactivate(),
        .spawn => {
            const cmd = g.vim_state.buf[0..g.vim_state.len];
            if (cmd.len == 0 or completion.spawnCommand(cmd)) {
                deactivate();
            } else {
                // Keep the prompt open with the typed buffer so the user can retry.
                log.warn("prompt: command spawn failed; keeping prompt active", .{});
                g.redraw_pending = true;
            }
        },
    }
}

fn activate() void {
    g.vim_state.reset();
    completion.clearGhost();
    g.view.layout_dirty = true;
    if (!completion.isCompletionsLoaded()) completion.loadCompletions();
    if (!completion.isHistLoaded()) completion.loadHistory(g.allocator);
    g.view.is_blink_visible = true;

    const cs = core.getState();
    const cookie = xcb.xcb_grab_keyboard(cs.conn, 0, cs.root, xcb.XCB_CURRENT_TIME, xcb.XCB_GRAB_MODE_ASYNC, xcb.XCB_GRAB_MODE_ASYNC);
    const grab_reply = xcb.xcb_grab_keyboard_reply(cs.conn, cookie, null);
    if (grab_reply == null) {
        log.warn("prompt: xcb_grab_keyboard_reply returned null: aborting activation", .{});
        return;
    }
    defer std.c.free(grab_reply);
    if (grab_reply.*.status != xcb.XCB_GRAB_STATUS_SUCCESS) {
        log.warn("prompt: keyboard grab failed (status {}): aborting activation", .{grab_reply.*.status});
        return;
    }
    g.is_active = true;
    g.view.layout_dirty = true;
    g.redraw_pending = true;
    // Force the bar to the top for the prompt's duration; reversed in deactivate.
    if (g.bar_handlers) |h| h.presentForPrompt();
    // No xcb_flush: the grab reply already drained the output buffer and
    // presentForPrompt flushes its own requests.
}

fn deactivate() void {
    g.is_active = false;
    // Mirror exactly the situations dispatch routed input through the handlers.
    if (g.addon_active) g.handlers.on_deactivate(&g.vim_state);
    const conn = core.getState().conn;
    _ = xcb.xcb_ungrab_keyboard(conn, xcb.XCB_CURRENT_TIME);
    _ = xcb.xcb_flush(conn);
    g.redraw_pending = true;
    // Return the bar to its pre-prompt state (e.g. re-hide under a fullscreen).
    if (g.bar_handlers) |h| h.dismissAfterPrompt();
}

fn drawHook(ctx: *contract.DrawCtx, x: u16) !contract.Painted {
    if (!g.is_active) return contract.Painted.nothing(x);
    const dc = segmod.castDraw(ctx);
    return contract.Painted.span(x, try draw(dc, x));
}

fn overlayDrawHook(ctx: *contract.DrawCtx, x: u16) !u16 {
    const dc = segmod.castDraw(ctx);
    return draw(dc, x);
}

pub const module = segmod.module("prompt", drawHook, null, .{ .mode = .unmeasured, .init = init, .deinit = deinit, .pollTimeoutMs = blinkPollTimeoutMs, .onPollWakeup = blinkTick, .handleKeypress = handlePromptKeypress, .consumeRedrawRequest = consumeRedrawRequest, .invalidate = invalidateReloadCaches, .invalidateReloadCaches = invalidateReloadCaches, .overlay = .{ .is_active = isActive, .toggle = toggle, .draw = overlayDrawHook, .needsRepaint = overlayNeedsRepaint } });
