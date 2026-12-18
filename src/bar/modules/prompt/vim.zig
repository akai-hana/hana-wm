//! Vim modal editing engine for the prompt segment.
//! Imports prompt.zig for basic input types and registers enhanced handlers.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;
const prompt = @import("prompt");

const XK = prompt.XK;
const Action = prompt.Action;
const Mode = prompt.Mode;
const EditorState = prompt.EditorState;

// Keysym payloads are owned by prompt (the one place they're derived from
// core.XK); vim re-aliases them so it never re-derives the same constants.
const xk_return = prompt.xk_return;
const xk_escape = prompt.xk_escape;
const xk_left = prompt.xk_left;
const xk_right = prompt.xk_right;
const xk_home = prompt.xk_home;
const xk_end = prompt.xk_end;

const Arg = union(enum) {
    none,
    find_char: u8,
    g_prefix,
};

const Prefix = struct {
    count: u32 = 0,
    op: u8 = 0,
    op_count: u32 = 0,
    arg: Arg = .none,
};

/// Owner state for the vim engine (P2-58): the pending command prefix, the
/// last f/t find (for `;` / `,` repeat), and the yank register. Single
/// main-thread instance; no loose module-level scalars.
const VimState = struct {
    prefix: Prefix = .{},
    last_find_kind: u8 = 0,
    last_find_ch: u8 = 0,
    yank_buf: []u8 = &.{},
    yank_len: usize = 0,
};
var g: VimState = .{};

const MotionResult = struct {
    pos: usize,
    inclusive: bool = false,
    range_start_override: ?usize = null,
};

fn resetPrefix() void {
    g.prefix = .{};
}

pub fn onDeactivate(vs: *EditorState) void {
    _ = vs;
    resetPrefix();
}

fn enterInsert(vs: *EditorState) void {
    vs.mode = .insert;
}

/// Handle a Ctrl-modified key.  Returns `.deactivate` for Ctrl+C. In insert
/// mode the readline editing set (Ctrl-U/A/E/K/H) falls through to the base
/// prompt handler so vim keeps the bare-prompt Ctrl behavior; normal mode
/// leaves the rest untouched (no vim semantics defined for them).
pub fn handleCtrl(vs: *EditorState, sym: xcb.xcb_keysym_t) Action {
    if (sym == 'c') return .deactivate;
    if (sym == 'w' and vs.mode == .insert) {
        ctrlW(vs);
        return .none;
    }
    if (vs.mode == .insert) return prompt.handleCtrl(vs, sym);
    return .none;
}

pub fn handleInsert(vs: *EditorState, sym: xcb.xcb_keysym_t) Action {
    if (sym == xk_escape) {
        clampCursorForMode(vs);
        vs.mode = .normal;
        resetPrefix();
        return .none;
    }
    return prompt.insertChar(vs, sym);
}

/// Arms an operator (d/c/y) on the first press, or on a doubled press
/// (dd/cc/yy) applies it to the whole (single-line) buffer. The prompt has
/// only one line, so doubled operators ignore any count prefix.
fn handleOperatorArm(vs: *EditorState, sym: xcb.xcb_keysym_t) Action {
    const op: u8 = @truncate(sym);
    if (g.prefix.op == 0) {
        g.prefix.op = op;
        g.prefix.op_count = g.prefix.count;
        g.prefix.count = 0;
        return .none;
    }
    if (g.prefix.op == op) {
        applyOperator(vs, op, .{ .pos = vs.len, .range_start_override = 0 });
    }
    resetPrefix();
    return .none;
}

fn execNormalKey(vs: *EditorState, sym: xcb.xcb_keysym_t, cnt: u32) Action {
    switch (sym) {
        xk_escape => {
            const act: Action = if (g.prefix.op == 0 and g.prefix.count == 0) .deactivate else .none;
            resetPrefix();
            return act;
        },

        xk_return => {
            resetPrefix();
            return .spawn;
        },

        'x', 'X', 'D', 'C', 's' => execDirectSym(vs, @truncate(sym), cnt),

        'p', 'P' => {
            const after = sym == 'p';
            for (0..cnt) |_| {
                if (!paste(vs, after)) break;
            }
        },

        '~' => for (0..cnt) |_| toggleCaseOnce(vs),

        'S' => {
            clearAndYankAll(vs);
            enterInsert(vs);
        },

        'i', 'I', 'a', 'A' => {
            vs.cursor = if (sym == 'I') firstNonBlank(vs) else if (sym == 'a') @min(vs.cursor + 1, vs.len) else if (sym == 'A') vs.len else vs.cursor;
            enterInsert(vs);
        },

        else => {},
    }

    resetPrefix();
    return .none;
}

pub fn handleNormal(vs: *EditorState, sym: xcb.xcb_keysym_t) Action {
    if (resolveMotionKey(vs, sym)) |res| {
        if (res.mr) |mr| {
            if (res.op == 0) setCursor(vs, mr) else applyOperator(vs, res.op, mr);
        }
        return .none;
    }

    if (sym == 'd' or sym == 'c' or sym == 'y') return handleOperatorArm(vs, sym);
    return execNormalKey(vs, sym, effectiveCount());
}

/// Clamp cursor to the last valid position for normal mode.
inline fn clampCursorForMode(vs: *EditorState) void {
    if (vs.len == 0) return;
    if (vs.cursor >= vs.len) vs.cursor = vs.len - 1;
}

fn tryAccumulateDigit(sym: xcb.xcb_keysym_t) bool {
    const digit = if (sym >= '1' and sym <= '9') @as(u32, @truncate(sym - '0')) else if (sym == '0' and g.prefix.count > 0) 0 else return false;
    g.prefix.count = @min(g.prefix.count *% 10 +% digit, 1_000_000);
    return true;
}

fn tryArmFindPrefix(sym: xcb.xcb_keysym_t) bool {
    if (sym == 'g') {
        g.prefix.arg = .g_prefix;
        return true;
    }
    if (sym == 'f' or sym == 'F' or sym == 't' or sym == 'T') {
        g.prefix.arg = .{ .find_char = @truncate(sym) };
        return true;
    }
    return false;
}

/// Position resolver for g-prefix motions (ge, gE, gg, g0, g$).
fn resolveGPrefixPos(vs: *EditorState, sym: xcb.xcb_keysym_t, cnt: u32) ?usize {
    return switch (sym) {
        'e' => wordScanBwd(true, vs, false, cnt),
        'E' => wordScanBwd(true, vs, true, cnt),
        'g', '0', xk_home => @as(usize, 0),
        '$', xk_end => vs.len,
        else => null,
    };
}

const MotionKeyResult = struct {
    mr: ?MotionResult = null,
    op: u8 = 0,
};

inline fn commitMotion(mr: MotionResult) MotionKeyResult {
    const op = g.prefix.op;
    resetPrefix();
    return .{ .mr = mr, .op = op };
}

fn resolveMotionKey(vs: *EditorState, sym: xcb.xcb_keysym_t) ?MotionKeyResult {
    if (g.prefix.arg == .find_char) return resolvePendingFindChar(vs, sym);
    if (g.prefix.arg == .g_prefix) return resolvePendingGPrefix(vs, sym);

    if (tryAccumulateDigit(sym)) return .{};

    const cnt = effectiveCount();

    // ;/, repeat last find.
    if (sym == ';' or sym == ',') {
        if (g.last_find_kind != 0) {
            const kind = if (sym == ',') reverseFindKind(g.last_find_kind) else g.last_find_kind;
            return commitMotion(motionFind(vs, kind, g.last_find_ch, cnt));
        }
        resetPrefix();
        return .{};
    }

    if (resolveSimpleMotion(vs, sym, cnt)) |mr| {
        return commitMotion(mr);
    }

    if (tryArmFindPrefix(sym)) return .{};

    return null;
}

fn resolvePendingFindChar(vs: *EditorState, sym: xcb.xcb_keysym_t) ?MotionKeyResult {
    if (!prompt.isPrintableAscii(sym)) {
        resetPrefix();
        return .{};
    }
    const ch: u8 = @truncate(sym);
    const kind = g.prefix.arg.find_char;
    g.last_find_kind = kind;
    g.last_find_ch = ch;
    const mr = motionFind(vs, kind, ch, effectiveCount());
    return commitMotion(mr);
}

fn resolvePendingGPrefix(vs: *EditorState, sym: xcb.xcb_keysym_t) ?MotionKeyResult {
    const pos = resolveGPrefixPos(vs, sym, effectiveCount()) orelse {
        resetPrefix();
        return .{};
    };
    const mr = MotionResult{ .pos = pos, .inclusive = (sym == 'e' or sym == 'E') };
    return commitMotion(mr);
}

fn resolveSimpleMotion(vs: *EditorState, sym: xcb.xcb_keysym_t, cnt: u32) ?MotionResult {
    return switch (sym) {
        'h', xk_left => MotionResult{ .pos = vs.cursor -| @as(usize, cnt) },
        'l', xk_right => MotionResult{ .pos = @min(vs.cursor + @as(usize, cnt), vs.len) },
        'w', 'W' => MotionResult{ .pos = wordScanFwd(false, vs, sym == 'W', cnt) },
        'b', 'B' => MotionResult{ .pos = wordScanBwd(false, vs, sym == 'B', cnt) },
        'e', 'E' => MotionResult{ .pos = wordScanFwd(true, vs, sym == 'E', cnt), .inclusive = true },
        '0', xk_home => MotionResult{ .pos = 0 },
        '^' => MotionResult{ .pos = firstNonBlank(vs) },
        '$', xk_end => MotionResult{ .pos = vs.len },
        else => null,
    };
}

fn setCursor(vs: *EditorState, mr: MotionResult) void {
    vs.cursor = @min(mr.pos, vs.len -| 1);
}

fn yankRange(vs: *EditorState, from: usize, to: usize) void {
    if (from >= to or to > vs.len) return;
    const n = to - from;
    if (n > g.yank_buf.len) return;
    @memcpy(g.yank_buf[0..n], vs.buf[from..to]);
    g.yank_len = n;
}

fn deleteAndYank(vs: *EditorState, from: usize, to: usize) void {
    yankRange(vs, from, to);
    prompt.deleteRange(vs, from, to);
}

fn clearAndYankAll(vs: *EditorState) void {
    yankRange(vs, 0, vs.len);
    vs.len = 0;
    vs.cursor = 0;
}

/// `p` pastes after the cursor, `P` before it: the same insert, differing only
/// in whether the cursor advances first. At end-of-buffer there is no "after"
/// position, so `p` leaves the cursor where it is and the two coincide.
/// On success the normal-mode cursor lands on the last pasted character;
/// returns false when nothing could be inserted (register empty or buffer
/// already at capacity).
fn paste(vs: *EditorState, after: bool) bool {
    if (g.yank_len == 0 or g.yank_len > g.yank_buf.len) return false;
    // A full buffer rejects the insert, so advancing first would move the
    // normal-mode cursor past the last character for a paste that never
    // happened.
    if (vs.max_input == 0 or vs.len + 1 >= vs.max_input) return false;
    if (after and vs.cursor < vs.len) vs.cursor += 1;
    const before_len = vs.len;
    prompt.insertSlice(vs, g.yank_buf[0..g.yank_len]);
    if (vs.len == before_len) return false;
    vs.cursor = prompt.boundaryFloor(vs.buf[0..vs.len], vs.cursor -| 1);
    return true;
}

inline fn toggleCaseChar(ch: u8) u8 {
    return if (std.ascii.isLower(ch)) std.ascii.toUpper(ch) else if (std.ascii.isUpper(ch)) std.ascii.toLower(ch) else ch;
}

fn toggleCaseOnce(vs: *EditorState) void {
    if (vs.cursor >= vs.len) return;
    const toggled = [_]u8{toggleCaseChar(vs.buf[vs.cursor])};
    prompt.overwriteAt(vs, vs.cursor, &toggled);
    if (vs.cursor + 1 < vs.len) vs.cursor += 1;
}

fn ctrlW(vs: *EditorState) void {
    if (vs.cursor == 0) return;
    prompt.deleteRange(vs, wordScanBwd(false, vs, false, 1), vs.cursor);
}

fn applyOperator(vs: *EditorState, op: u8, mr: MotionResult) void {
    const from: usize, const to: usize = blk: {
        if (mr.range_start_override) |rso|
            break :blk .{ rso, @min(mr.pos, vs.len) };
        const inc: usize = @intFromBool(mr.inclusive);
        if (mr.pos >= vs.cursor)
            break :blk .{ vs.cursor, @min(mr.pos + inc, vs.len) };
        break :blk .{ mr.pos, @min(vs.cursor + inc, vs.len) };
    };

    if (from >= to) {
        // A zero-width range still enters INSERT for change operators, so
        // cc on an empty buffer and C/s at a collapsed range behave as changes.
        if (op == 'c') enterInsert(vs);
        return;
    }

    switch (op) {
        'd', 'c' => {
            deleteAndYank(vs, from, to);
            if (op == 'c') enterInsert(vs);
        },
        'y' => {
            yankRange(vs, from, to);
            vs.cursor = from;
        },
        else => {},
    }
}

fn execDirectSym(vs: *EditorState, sym: u8, cnt: u32) void {
    const op: u8 = if (sym == 'x' or sym == 'X' or sym == 'D') 'd' else 'c';
    const pos: usize = switch (sym) {
        'X' => vs.cursor -| @as(usize, cnt),
        'D', 'C' => vs.len,
        else => @min(vs.cursor + @as(usize, cnt), vs.len),
    };
    applyOperator(vs, op, .{ .pos = pos });
}

/// Counts of 0 mean 1 (vim convention: no count = repeat once). Saturating
/// multiply: chained count prefixes can push the product past u32 max (1e6 x
/// 1e6); consumers clamp against buffer bounds anyway, so saturate instead of
/// overflowing.
fn effectiveCount() u32 {
    return @max(g.prefix.count, 1) *| @max(g.prefix.op_count, 1);
}

inline fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Character class for word motions.  `big=true` collapses to space/non-space.
inline fn charClass(big: bool, ch: u8) u2 {
    if (ch == ' ') return 0;
    return if (big or isWordChar(ch)) 2 else 1;
}

fn firstNonBlank(vs: *EditorState) usize {
    var p: usize = 0;
    while (p < vs.len and vs.buf[p] == ' ') p += 1;
    return p;
}

fn wordScanFwd(comptime end: bool, vs: *EditorState, big: bool, cnt: u32) usize {
    var p = vs.cursor;
    for (0..cnt) |_| {
        if (p >= vs.len) break;
        if (comptime end) {
            p += 1;
            while (p < vs.len and vs.buf[p] == ' ') p += 1;
            if (p >= vs.len) break;
            const cls = charClass(big, vs.buf[p]);
            while (p + 1 < vs.len and charClass(big, vs.buf[p + 1]) == cls) p += 1;
        } else {
            const cls = charClass(big, vs.buf[p]);
            while (p < vs.len and charClass(big, vs.buf[p]) == cls) p += 1;
            while (p < vs.len and vs.buf[p] == ' ') p += 1;
        }
    }
    return if (comptime end) @min(p, vs.len -| 1) else p;
}

fn wordScanBwd(comptime end: bool, vs: *EditorState, big: bool, cnt: u32) usize {
    var p = vs.cursor;
    for (0..cnt) |_| {
        if (p == 0) break;
        if (comptime end) {
            const cls0 = charClass(big, vs.buf[p]);
            if (cls0 != 0) {
                while (p > 0 and charClass(big, vs.buf[p - 1]) == cls0) p -= 1;
            }
            if (p == 0) break;
            p -= 1;
            while (p > 0 and vs.buf[p] == ' ') p -= 1;
        } else {
            while (p > 0 and vs.buf[p - 1] == ' ') p -= 1;
            if (p == 0) break;
            const cls = charClass(big, vs.buf[p - 1]);
            while (p > 0 and charClass(big, vs.buf[p - 1]) == cls) p -= 1;
        }
    }
    return p;
}

fn motionFind(vs: *EditorState, kind: u8, ch: u8, cnt: u32) MotionResult {
    var p: usize = vs.cursor;
    for (0..cnt) |_| {
        switch (kind) {
            'f', 't' => {
                var q = p + 1;
                while (q < vs.len and vs.buf[q] != ch) q += 1;
                if (q < vs.len) p = if (kind == 't') q - 1 else q else break;
            },
            'F', 'T' => {
                if (p == 0) break;
                var q = p - 1;
                while (q > 0 and vs.buf[q] != ch) q -= 1;
                if (vs.buf[q] != ch) break;
                p = if (kind == 'T') q + 1 else q;
            },
            else => {},
        }
    }
    return .{ .pos = p, .inclusive = (kind == 'f' or kind == 'F') };
}

fn reverseFindKind(kind: u8) u8 {
    return switch (kind) {
        'f', 'F', 't', 'T' => kind ^ 0x20,
        else => kind,
    };
}

fn modeLabel(m: Mode) []const u8 {
    return switch (m) {
        .insert => "[INSERT]",
        .normal => "[NORMAL]",
    };
}

pub fn init(allocator: std.mem.Allocator, max_input: usize) !void {
    // Reset before allocating: a failed init must not leave a stale register
    // length or prefix behind from an earlier lifecycle.
    g = .{};
    g.yank_buf = try allocator.alloc(u8, max_input);
}

pub fn deinit(allocator: std.mem.Allocator) void {
    if (g.yank_buf.len > 0) allocator.free(g.yank_buf);
    // Clear the whole owner state (length, prefix, last find), not just the
    // freed slice: a later init must not paste stale or uninitialized bytes.
    g = .{};
}

pub fn register() void {
    prompt.registerHandlers(.{
        .handle_insert = handleInsert,
        .handle_normal = handleNormal,
        .handle_ctrl = handleCtrl,
        .on_deactivate = onDeactivate,
        .mode_label = modeLabel,
    });
}

/// This module's prompt-addon binding. Membership in `prompt_subs.addons`
/// comes from file presence alone (build.zig's sub-registry generation), so
/// dropping this file silently reverts the prompt to its basic editor with no
/// core edits.
pub const addon: prompt.Addon = .{
    .register = register,
    .init = init,
    .deinit = deinit,
};
