//! Word-at-cursor completion logic.
//!
//! `updateGhost` matches the token under the CURSOR rather than a prefix of
//! the line: a prefix match bails on ANY space in the buffer, so the second
//! and later words of a command never complete -- typing "git ch" shows no
//! ghost even with "checkout" sitting in the executable table.
//!
//! `wordAtCursor` is the whole policy in one pure function, and it is public
//! precisely so it can be pinned here without the module's global state -- the
//! ghost itself lives in `g`, which no test can seed. What is pinned is the
//! behavior: a token after a space is found, and the reported offset points at
//! the token's first byte.

// Declared here, next to the imports that make it necessary.
// build-gate: vim, seg_prompt

const std = @import("std");
const testing = std.testing;

const prompt = @import("bar.prompt");
const completion = @import("bar.completion");
const libc = @import("c_libc");
const io = std.Options.debug_io;
const wordAtCursor = prompt.wordAtCursor;

fn updateGhost(es: *const prompt.EditorState) void {
    completion.updateGhost(es.mode == .insert, es.buf[0..es.len], es.cursor);
}

test "a single-word buffer is one token at offset 0" {
    const w = wordAtCursor("git", 3);
    try testing.expectEqualStrings("git", w.token);
    try testing.expectEqual(@as(usize, 0), w.start);
}

test "the token under the cursor is the LAST word, not the first" {
    // Regression: with a space present, completion must not give up entirely --
    // the token under the cursor is still found.
    const w = wordAtCursor("git ch", 6);
    try testing.expectEqualStrings("ch", w.token);
    try testing.expectEqual(@as(usize, 4), w.start);
}

test "the whole line is one token when it has no space" {
    const w = wordAtCursor("checkout", 8);
    try testing.expectEqualStrings("checkout", w.token);
    try testing.expectEqual(@as(usize, 0), w.start);
}

test "a mid-buffer cursor takes the word it is inside, not the rest" {
    // The cursor bounds the token: text after the cursor is not part of it.
    // This is what lets the same helper serve the completion sources, which
    // always pass a cursor at the end of their own slice.
    const w = wordAtCursor("git checkout main", 3);
    try testing.expectEqualStrings("git", w.token);
    try testing.expectEqual(@as(usize, 0), w.start);
}

test "a cursor inside the second word yields that word alone" {
    const w = wordAtCursor("git checkout", 5);
    try testing.expectEqualStrings("c", w.token);
    try testing.expectEqual(@as(usize, 4), w.start);
}

test "consecutive spaces collapse: the token starts after the last one" {
    // "git  ch" -- the token must not carry a leading space, or every
    // startsWith comparison downstream fails on a space the user never sees.
    const w = wordAtCursor("git  ch", 7);
    try testing.expectEqualStrings("ch", w.token);
    try testing.expectEqual(@as(usize, 5), w.start);
}

test "a trailing space yields an empty token, not the previous word" {
    // Nothing is being typed yet at the cursor, so there is nothing to
    // complete. Returning the previous word here would ghost its own tail.
    const w = wordAtCursor("git ", 4);
    try testing.expectEqualStrings("", w.token);
    try testing.expectEqual(@as(usize, 4), w.start);
}

test "an empty buffer yields an empty token" {
    const w = wordAtCursor("", 0);
    try testing.expectEqualStrings("", w.token);
    try testing.expectEqual(@as(usize, 0), w.start);
}

test "a cursor past the end clamps instead of slicing out of bounds" {
    // The cursor is threaded from the editor's own length, but a defensive
    // clamp here is what keeps this a total function: the alternative is a
    // panic in the middle of a keystroke handler.
    const w = wordAtCursor("git ch", 99);
    try testing.expectEqualStrings("ch", w.token);
    try testing.expectEqual(@as(usize, 4), w.start);
}

test "CompletionSource names both lookup strategies the union replaced" {
    // The union exists so priority lives in one list. Pin the members so a
    // rename that silently drops a source is a compile error at the call site
    // rather than a source that is never consulted.
    try testing.expectEqual(@as(usize, 2), @typeInfo(prompt.CompletionSource).@"enum".field_names.len);
}

test "history completion matches the token under the cursor, not the first word" {
    // A multi-word history line must complete its last word. Comparing the
    // history entry's first byte against the token rejected every such match
    // before the token split was even consulted.
    const tail = prompt.historyCompletion("ch", "git checkout") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("eckout", tail);
    const arg = prompt.historyCompletion("ma", "git checkout main") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("in", arg);

    // An exact match has nothing left to ghost, and a different last word is
    // not a completion just because the first word matches.
    try testing.expect(prompt.historyCompletion("checkout", "git checkout") == null);
    try testing.expect(prompt.historyCompletion("ch", "git commit") == null);
}

test "history load keeps file-newest first and reserves slots for later sources" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".local/share/drun");

    // An overgrown run-history file: 140 distinct lines plus two entries that
    // share a prefix, oldest first on disk.
    var run_buf: [4096]u8 = undefined;
    var run_len: usize = 0;
    for (0..140) |i| {
        const line = try std.fmt.bufPrint(run_buf[run_len..], "run{d:0>3}\n", .{i});
        run_len += line.len;
    }
    for ([_][]const u8{ "prefix_old\n", "prefix_new\n" }) |line| {
        @memcpy(run_buf[run_len..][0..line.len], line);
        run_len += line.len;
    }
    const run_file = try tmp.dir.createFile(io, ".local/share/drun/history", .{});
    defer run_file.close(io);
    try run_file.writePositionalAll(io, run_buf[0..run_len], 0);

    // A later source (bash) must still get a slot after the run file fills
    // its reserved budget.
    const bash_file = try tmp.dir.createFile(io, ".bash_history", .{});
    defer bash_file.close(io);
    try bash_file.writePositionalAll(io, "bash_unique_command\n", 0);

    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home_len = try tmp.dir.realPath(io, &home_buf);
    const home = try testing.allocator.dupeSentinel(u8, home_buf[0..home_len], 0);
    defer testing.allocator.free(home);

    const home_key: [:0]const u8 = "HOME";
    const prior = std.c.getenv("HOME");
    const prior_z: ?[:0]u8 = if (prior) |p| try testing.allocator.dupeSentinel(u8, std.mem.span(p), 0) else null;
    defer {
        if (prior_z) |v| {
            _ = libc.setenv(home_key.ptr, v.ptr, 1);
            testing.allocator.free(v);
        } else {
            _ = libc.unsetenv(home_key.ptr);
        }
    }
    if (libc.setenv(home_key.ptr, home.ptr, 1) != 0) return error.SetenvFailed;

    completion.loadHistory(testing.allocator);

    var es = try prompt.EditorState.init(testing.allocator, 64);
    defer es.deinit();

    // Within one file, the newest entry wins (last line on disk).
    prompt.insertSlice(&es, "prefix_");
    updateGhost(&es);
    try testing.expectEqualStrings("new", completion.ghost());

    prompt.EditorState.reset(&es);
    prompt.insertSlice(&es, "run");
    updateGhost(&es);
    try testing.expectEqualStrings("139", completion.ghost());

    // The bash entry survived the run file's budget reservation.
    prompt.EditorState.reset(&es);
    prompt.insertSlice(&es, "bash_u");
    updateGhost(&es);
    try testing.expectEqualStrings("nique_command", completion.ghost());
}
