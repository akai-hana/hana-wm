//! Pure prompt line editor: buffer storage, UTF-8 boundary helpers, basic
//! insert/control key handling, and mode/handler vocabulary. Rendering,
//! completion, addon lifecycle, and the prompt runtime state stay in
//! `prompt.zig`.

const std = @import("std");
const core = @import("core");
const xcb = core.xcb;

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

/// Per-key dispatch hooks installed by the modal addon. The default set keeps
/// the plain insert-mode editor working with no addon loaded.
pub const Handlers = struct {
    handle_insert: *const fn (*EditorState, xcb.xcb_keysym_t) Action = handleInsertBasic,
    handle_normal: *const fn (*EditorState, xcb.xcb_keysym_t) Action = struct {
        fn f(_: *EditorState, _: xcb.xcb_keysym_t) Action {
            return .none;
        }
    }.f,
    handle_ctrl: *const fn (*EditorState, xcb.xcb_keysym_t) Action = handleCtrl,
    on_deactivate: *const fn (*EditorState) void = onDeactivate,
    mode_label: *const fn (Mode) []const u8 = struct {
        fn f(_: Mode) []const u8 {
            return "";
        }
    }.f,
};
