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
const line_editor = @import("line_editor");

// The vim engine is a prompt addon: its lifecycle rides the generated
// `bar.prompt_subs` registry, so this module never names it; dropping vim.zig
// just shortens `subs`.
pub const Addon = struct { register: *const fn () void, init: *const fn (std.mem.Allocator, usize) anyerror!void, deinit: *const fn (std.mem.Allocator) void };

pub const Binding = Addon;
pub const subs = @import("bar.prompt_subs").subs;

// Line editor re-exports: the pure editor state, UTF-8 helpers, and default
// handler set live in `line_editor.zig`; this module owns only runtime state,
// rendering, completion, and addon lifecycle.
pub const XK = line_editor.XK;
pub const xk_return = line_editor.xk_return;
pub const xk_escape = line_editor.xk_escape;
pub const xk_left = line_editor.xk_left;
pub const xk_right = line_editor.xk_right;
pub const xk_home = line_editor.xk_home;
pub const xk_end = line_editor.xk_end;
pub const default_max_input = line_editor.default_max_input;
pub const Action = line_editor.Action;
pub const Mode = line_editor.Mode;
pub const EditorState = line_editor.EditorState;
pub const Handlers = line_editor.Handlers;
pub const isPrintableAscii = line_editor.isPrintableAscii;
pub const insertSlice = line_editor.insertSlice;
pub const deleteRange = line_editor.deleteRange;
pub const overwriteAt = line_editor.overwriteAt;
pub const boundaryFloor = line_editor.boundaryFloor;
pub const boundaryCeil = line_editor.boundaryCeil;
pub const codepointEnd = line_editor.codepointEnd;
pub const handleCtrl = line_editor.handleCtrl;
pub const handleInsertBasic = line_editor.handleInsertBasic;
pub const insertChar = line_editor.insertChar;

// Installed by the modal addon through `prompt.subs`; stays here because it
// flips runtime state (`handlers`, `addon_active`).
pub fn registerHandlers(h: Handlers) void {
    promptState.handlers = h;
    promptState.addon_active = true;
}

fn modeLabel(mode: Mode) []const u8 {
    return promptState.handlers.mode_label(mode);
}

fn modeHintWidth(mode: Mode, dc: *drawing.DrawContext, cache: *?u16) u16 {
    const text = modeLabel(mode);
    if (text.len == 0) {
        // Never memoise "no hint": a label installed later must be measured.
        cache.* = null;
        return 0;
    }
    return measureCached(cache, dc, text);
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
    promptState.view = .{};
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
    if (promptState.view.cached_caret_top == null) {
        const asc, const desc = dc.metrics();
        const font_h: u16 = @intCast(@max(0, @as(i32, asc) + @as(i32, desc)));
        const asc_u: u16 = @intCast(@max(0, @as(i32, asc)));
        promptState.view.cached_caret_top = dc.baselineY(height) -| asc_u;
        promptState.view.cached_caret_h = @min(font_h, height);
    }
}

fn promptWidth(dc: *drawing.DrawContext, prompt: []const u8) u16 {
    return measureCached(&promptState.view.cached_prompt_w, dc, prompt);
}

fn refreshLayoutCache(dc: *drawing.DrawContext, height: u16, prompt: []const u8, prompt_w: u16, vim_state: *const EditorState, pre_cur_text: []const u8, max_scroll_px: u16) void {
    if (!promptState.view.layout_dirty and height == promptState.view.cached_height) return;

    if (promptState.view.layout_dirty) promptState.view.cached_pre_w = dc.measureTextWidth(pre_cur_text);
    // When only the height changed, text and cursor are unchanged: cached_pre_w
    // stays valid.
    promptState.view.cached_caret_w = if (vim_state.mode == .insert)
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
    const cursor_right = prompt_w +| promptState.view.cached_pre_w +| promptState.view.cached_caret_w;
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
    promptState.view.cached_scroll_x = scroll_x;
    promptState.view.cached_height = height;
    promptState.view.layout_dirty = false;
}

fn drawPill(dc: *drawing.DrawContext, height: u16, baseline: u16, text_left_x: u16, text_end_x: u16, vim_state: *const EditorState, accent: types.Color) ?u16 {
    const pill_h_pad: u16 = 6;
    const white = types.Color.rgba(0xFFFFFFFF);

    const mode_idx: usize = @backingInt(vim_state.mode);
    const mode_w: u16 = if (promptState.addon_active)
        modeHintWidth(vim_state.mode, dc, &promptState.view.cached_mode_w[mode_idx])
    else
        0;
    const mode_label = if (promptState.addon_active) modeLabel(vim_state.mode) else "";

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
    const caret_top = promptState.view.cached_caret_top.?;
    const caret_h = promptState.view.cached_caret_h.?;
    if (promptState.view.is_blink_visible and px.* >= @as(i32, text_left_x) and px.* < @as(i32, scroll_end_x)) dc.fillRect(@intCast(px.*), caret_top, cursor_width, caret_h, accent);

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
    drawBlockCursor(dc, px, style, vim_state.buf, lo, hi, promptState.view.cached_caret_w);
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

    var px: i32 = @as(i32, text_left_x) - @as(i32, promptState.view.cached_scroll_x);
    try drawScrollSpan(false, dc, &px, text_left_x, scroll_end_x, baseline, prompt, prompt_w, accent);

    // Pre-cursor span is identical in both modes; only the caret differs.
    if (pre_cur_text.len > 0)
        try drawScrollSpan(false, dc, &px, text_left_x, scroll_end_x, baseline, pre_cur_text, promptState.view.cached_pre_w, fg);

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

var promptState: State = .{};

fn isActive() bool {
    return promptState.is_active;
}

fn blinkPollTimeoutMs() i32 {
    if (!promptState.is_active or promptState.vim_state.mode != .insert) return -1;
    return cursor_blink_ms;
}

fn blinkTick() void {
    if (!promptState.is_active or promptState.vim_state.mode != .insert) return;
    promptState.view.is_blink_visible = !promptState.view.is_blink_visible;
    promptState.view.blink_repaint = true;
}

fn overlayNeedsRepaint() bool {
    return promptState.view.blink_repaint;
}

fn consumeRedrawRequest() bool {
    const pending = promptState.redraw_pending;
    promptState.redraw_pending = false;
    return pending;
}

fn init(allocator: std.mem.Allocator, conn: *const contract.Connection, bar_handlers: ?*const segmod.BarHandlers) !void {
    // The keysym is resolved by the core XKB state before reaching the prompt.
    _ = conn;
    if (promptState.vim_state.buf.len != 0) return; // already initialised
    // A disabled->enabled cycle never runs applyReload's cache invalidation.
    invalidateReloadCaches();
    promptState.bar_handlers = bar_handlers;
    promptState.allocator = allocator;
    promptState.vim_state = try EditorState.init(allocator, default_max_input);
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
    if (promptState.is_active) deactivate();
    inline for (subs) |s| s.deinit(allocator);
    if (promptState.vim_state.buf.len != 0) promptState.vim_state.deinit();
    promptState = .{};
    invalidateReloadCaches();
}

fn toggle() void {
    if (promptState.is_active) deactivate() else activate();
}

fn closeWindowOrPromptUnderCursor() bool {
    const cs = core.getState();
    const ptr_cookie = xcb.xcb_query_pointer(cs.conn, cs.root);
    const ptr_reply = xcb.xcb_query_pointer_reply(cs.conn, ptr_cookie, null);
    defer if (ptr_reply) |r| std.c.free(r);

    const child: u32 = if (ptr_reply) |r| r.*.child else 0;

    if (promptState.bar_handlers) |h| if (h.isBarWindow(child)) {
        deactivate();
        return true;
    };
    return child == 0 or child == cs.root;
}

fn handlePromptKeypress(event: *const contract.KeyPress, bound_action: ?*const types.Action) bool {
    if (!promptState.is_active) return false;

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
        const action = promptState.handlers.handle_ctrl(&promptState.vim_state, ctrl_sym);
        return finishKeyPress(action, false);
    }

    // Tab: accept the ghost completion.
    if (sym == @backingInt(XK.Tab) and promptState.vim_state.mode == .insert) return acceptGhost();

    // No installed handler means no modal engine: insert mode falls back to the
    // basic editor.
    const action = if (!promptState.addon_active and promptState.vim_state.mode == .insert)
        handleInsertBasic(&promptState.vim_state, sym)
    else switch (promptState.vim_state.mode) {
        .insert => promptState.handlers.handle_insert(&promptState.vim_state, sym),
        .normal => promptState.handlers.handle_normal(&promptState.vim_state, sym),
    };
    return finishKeyPress(action, true);
}

fn finishKeyPress(action: Action, refresh_blink: bool) bool {
    handleAction(action);
    completion.updateGhost(promptState.vim_state.mode == .insert, promptState.vim_state.buf[0..promptState.vim_state.len], promptState.vim_state.cursor);
    if (refresh_blink) promptState.view.is_blink_visible = true;
    promptState.view.layout_dirty = true;
    promptState.redraw_pending = true;
    return true;
}

fn acceptGhost() bool {
    const ghost = completion.ghost();
    const room = promptState.vim_state.max_input -| 1 -| promptState.vim_state.len;
    const n_ghost: usize = if (ghost.len > 0 and promptState.vim_state.cursor == promptState.vim_state.len)
        boundaryFloor(ghost, @min(ghost.len, room))
    else
        0;
    if (n_ghost > 0) insertSlice(&promptState.vim_state, ghost[0..n_ghost]);
    return finishKeyPress(.none, true);
}

fn draw(ctx: *segmod.DrawCtx, x: u16) !u16 {
    // Clearing before the draw means a draw error still consumes the request,
    // so a failing overlay can't re-request forever.
    promptState.view.blink_repaint = false;
    return drawActive(ctx.dc, ctx.config, ctx.height, x, ctx.width, &promptState.vim_state);
}

fn handleAction(action: Action) void {
    switch (action) {
        .none => {},
        .deactivate => deactivate(),
        .spawn => {
            const cmd = promptState.vim_state.buf[0..promptState.vim_state.len];
            if (cmd.len == 0 or completion.spawnCommand(cmd)) {
                deactivate();
            } else {
                // Keep the prompt open with the typed buffer so the user can retry.
                log.warn("prompt: command spawn failed; keeping prompt active", .{});
                promptState.redraw_pending = true;
            }
        },
    }
}

fn activate() void {
    promptState.vim_state.reset();
    completion.clearGhost();
    promptState.view.layout_dirty = true;
    if (!completion.isCompletionsLoaded()) completion.loadCompletions();
    if (!completion.isHistLoaded()) completion.loadHistory(promptState.allocator);
    promptState.view.is_blink_visible = true;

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
    promptState.is_active = true;
    promptState.view.layout_dirty = true;
    promptState.redraw_pending = true;
    // Force the bar to the top for the prompt's duration; reversed in deactivate.
    if (promptState.bar_handlers) |h| h.presentForPrompt();
    // No xcb_flush: the grab reply already drained the output buffer and
    // presentForPrompt flushes its own requests.
}

fn deactivate() void {
    promptState.is_active = false;
    // Mirror exactly the situations dispatch routed input through the handlers.
    if (promptState.addon_active) promptState.handlers.on_deactivate(&promptState.vim_state);
    const conn = core.getState().conn;
    _ = xcb.xcb_ungrab_keyboard(conn, xcb.XCB_CURRENT_TIME);
    _ = xcb.xcb_flush(conn);
    promptState.redraw_pending = true;
    // Return the bar to its pre-prompt state (e.g. re-hide under a fullscreen).
    if (promptState.bar_handlers) |h| h.dismissAfterPrompt();
}

fn drawHook(ctx: *contract.DrawCtx, x: u16) !contract.Painted {
    if (!promptState.is_active) return contract.Painted.nothing(x);
    const dc = segmod.castDraw(ctx);
    return contract.Painted.span(x, try draw(dc, x));
}

fn overlayDrawHook(ctx: *contract.DrawCtx, x: u16) !u16 {
    const dc = segmod.castDraw(ctx);
    return draw(dc, x);
}

pub const module = segmod.module("prompt", drawHook, null, .{
    .mode = .unmeasured,
    .segment = .{
        .init = init,
        .deinit = deinit,
        .pollTimeoutMs = blinkPollTimeoutMs,
        .onPollWakeup = blinkTick,
        .handleKeypress = handlePromptKeypress,
        .consumeRedrawRequest = consumeRedrawRequest,
        .invalidate = invalidateReloadCaches,
        .invalidateReloadCaches = invalidateReloadCaches,
        .overlay = .{
            .is_active = isActive,
            .toggle = toggle,
            .draw = overlayDrawHook,
            .needsRepaint = overlayNeedsRepaint,
        },
    },
});
