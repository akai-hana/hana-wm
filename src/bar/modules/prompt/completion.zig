//! The prompt's completion provider: the sorted `$PATH` executable table, command history, and ghost-text suggestions.

const std = @import("std");

const log = std.log.scoped(.completion);
const spawn = @import("spawn");
const fallback = @import("fallback");
const snapshot = @import("snapshot");

const max_completions: usize = 1024;
const max_completion_len: usize = 64;
const max_history: usize = 128;
// Matches the prompt's input capacity: a longer line could never be typed.
const max_history_line: usize = 256;
// History-file path scratch (HOME + suffix), shared by append and load.
const history_path_buf_len = 512;

const run_history_suffix = ".local/share/drun/history";

const CompState = struct {
    // `max_completions` fixed zero-terminated slots; `comp_count` is the live
    // length and later slots are stale.
    comp_names: [max_completions][max_completion_len + 1:0]u8 = @splat(@splat(0)),
    comp_count: usize = 0,

    ghost_buf: [max_completion_len:0]u8 = @splat(0),
    ghost_len: usize = 0,

    hist_entries: [max_history][max_history_line + 1:0]u8 = @splat(@splat(0)),
    hist_count: usize = 0,
    hist_head: usize = 0,
    is_hist_loaded: bool = false,
    // Attempted-at-all flag, separate from comp_count: an empty result must not
    // re-scan $PATH on every activation.
    is_completions_loaded: bool = false,
};

var completionState: CompState = .{};

pub fn ghost() []const u8 {
    return completionState.ghost_buf[0..completionState.ghost_len];
}

pub fn clearGhost() void {
    completionState.ghost_len = 0;
}

pub fn isCompletionsLoaded() bool {
    return completionState.is_completions_loaded;
}

pub fn isHistLoaded() bool {
    return completionState.is_hist_loaded;
}

pub fn loadCompletions() void {
    completionState.comp_count = 0;
    // Mark attempted up front so a missing $PATH never re-triggers the scan.
    completionState.is_completions_loaded = true;
    const path_env_ptr = std.c.getenv("PATH") orelse return;
    const path_env = std.mem.span(path_env_ptr);

    const io = std.Options.debug_io;

    var dir_it = fallback.dirIterator(path_env);
    outer: while (dir_it.next()) |dir_path| {
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            // `unknown` (no d_type) stays a candidate; the executable probe is
            // the real test.
            if (entry.kind != .unknown and entry.kind != .file and entry.kind != .sym_link) continue;
            if (!isRunnableFile(dir_path, entry.name)) continue;
            if (offerCompletion(entry.name)) break :outer;
        }
    }

    // Sort for O(log n) binary search in updateGhost.
    const entries = completionState.comp_names[0..completionState.comp_count];
    std.sort.pdq([max_completion_len + 1:0]u8, entries, {}, struct {
        fn lt(_: void, a: [max_completion_len + 1:0]u8, b: [max_completion_len + 1:0]u8) bool {
            return std.mem.order(u8, std.mem.sliceTo(&a, 0), std.mem.sliceTo(&b, 0)) == .lt;
        }
    }.lt);
}

fn isRunnableFile(dir_path: []const u8, name: []const u8) bool {
    if (name.len == 0 or name.len > max_completion_len) return false;
    if (name[0] == '.') return false;

    var full_path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    return fallback.exeInDir(&full_path_buf, dir_path, name);
}

fn offerCompletion(name: []const u8) bool {
    const slot = &completionState.comp_names[completionState.comp_count];
    @memcpy(slot[0..name.len], name);
    slot[name.len] = 0;
    completionState.comp_count += 1;
    return completionState.comp_count >= max_completions;
}

fn compLowerBound(prefix: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = completionState.comp_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, compName(mid), prefix) == .lt) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn compName(i: usize) []const u8 {
    return std.mem.sliceTo(&completionState.comp_names[i], 0);
}

fn histEntry(i: usize) []const u8 {
    return std.mem.sliceTo(&completionState.hist_entries[(completionState.hist_head + i) % max_history], 0);
}

inline fn setGhost(suffix: []const u8) void {
    const n = @min(suffix.len, max_completion_len);
    @memcpy(completionState.ghost_buf[0..n], suffix[0..n]);
    completionState.ghost_len = n;
}

const WordAtCursor = struct { token: []const u8, start: usize };

pub fn wordAtCursor(buf: []const u8, cursor: usize) WordAtCursor {
    const upto = buf[0..@min(cursor, buf.len)];
    const start = if (std.mem.lastIndexOfScalar(u8, upto, ' ')) |i| i + 1 else 0;
    return .{ .token = upto[start..], .start = start };
}

pub const CompletionSource = enum { history, executables };

fn completeToken(token: []const u8, source: CompletionSource) ?[]const u8 {
    if (token.len == 0) return null;
    return switch (source) {
        .history => completeFromHistory(token),
        .executables => completeFromExecutables(token),
    };
}

pub fn historyCompletion(token: []const u8, entry: []const u8) ?[]const u8 {
    if (token.len == 0 or entry.len == 0) return null;
    const target = wordAtCursor(entry, entry.len).token;
    if (target.len <= token.len) return null;
    if (!std.mem.startsWith(u8, target, token)) return null;
    const rest = target[token.len..];
    return if (rest.len == 0) null else rest;
}

fn completeFromHistory(token: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < completionState.hist_count) : (i += 1) {
        if (historyCompletion(token, histEntry(i))) |tail| return tail;
    }
    return null;
}

fn completeFromExecutables(token: []const u8) ?[]const u8 {
    var i: usize = compLowerBound(token);
    while (i < completionState.comp_count) : (i += 1) {
        const name = compName(i);
        if (!std.mem.startsWith(u8, name, token)) return null; // past all matches
        if (name.len <= token.len) continue; // exact match, not a completion
        return name[token.len..];
    }
    return null;
}

pub fn updateGhost(is_insert: bool, buf: []const u8, cursor: usize) void {
    completionState.ghost_len = 0;

    if (!is_insert or buf.len == 0 or cursor != buf.len) return;

    // The token under the cursor, so an ARGUMENT completes.
    const word = wordAtCursor(buf, buf.len);
    if (word.token.len == 0) return;

    for ([_]CompletionSource{ .history, .executables }) |source| {
        if (completeToken(word.token, source)) |suffix| {
            setGhost(suffix);
            return;
        }
    }
}

fn histPrepend(cmd: []const u8) bool {
    if (cmd.len == 0 or cmd.len > max_history_line) return false;
    // Shell convention: re-running the newest command must not stack the ring.
    if (completionState.hist_count > 0 and std.mem.eql(u8, histEntry(0), cmd)) return false;

    completionState.hist_head = if (completionState.hist_head == 0) max_history - 1 else completionState.hist_head - 1;
    const slot = &completionState.hist_entries[completionState.hist_head];
    @memcpy(slot[0..cmd.len], cmd);
    slot[cmd.len] = 0;
    if (completionState.hist_count < max_history) completionState.hist_count += 1;
    return true;
}

fn histAppendToFile(cmd: []const u8) void {
    if (cmd.len == 0) return;
    const home = std.mem.span(std.c.getenv("HOME") orelse {
        log.warn("prompt: HOME unset; command history not persisted", .{});
        return;
    });

    var path_buf: [history_path_buf_len]u8 = undefined;
    const file_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ home, run_history_suffix }) catch {
        log.warn("prompt: history path exceeds {d} bytes; not persisted", .{history_path_buf_len});
        return;
    };

    const io = std.Options.debug_io;
    const parent = std.fs.path.dirname(file_path) orelse return;
    _ = std.Io.Dir.cwd().createDirPathStatus(io, parent, @fromBackingInt(@intCast(0o700))) catch |err| {
        log.warn("prompt: could not create history directory ({s}): {s}", .{ @errorName(err), parent });
        return;
    };

    // `truncate = false` appends: there is no append flag, so the write offset
    // comes from the current end of file.
    var file = std.Io.Dir.cwd().createFile(io, file_path, .{ .truncate = false, .permissions = @fromBackingInt(@intCast(snapshot.restricted_file_mode)) }) catch |err| {
        log.warn("prompt: could not open history file ({s}): {s}", .{ @errorName(err), file_path });
        return;
    };
    defer file.close(io);

    const end = (file.stat(io) catch |err| {
        log.warn("prompt: could not stat history file ({s}): {s}", .{ @errorName(err), file_path });
        return;
    }).size;
    file.writePositionalAll(io, cmd, end) catch |err| {
        log.warn("prompt: could not write history entry ({s}): {s}", .{ @errorName(err), file_path });
        return;
    };
    file.writePositionalAll(io, "\n", end + cmd.len) catch |err| {
        log.warn("prompt: could not terminate history entry ({s}): {s}", .{ @errorName(err), file_path });
    };
}

fn histParseLine(line: []const u8, out: []u8) usize {
    if (line.len == 0) return 0;

    var cmd = line;

    if (std.mem.startsWith(u8, cmd, "- cmd: ")) {
        cmd = cmd["- cmd: ".len..];
    } else if (cmd.len > 2 and cmd[0] == ':' and cmd[1] == ' ') {
        if (std.mem.indexOfScalar(u8, cmd, ';')) |semi| cmd = cmd[semi + 1 ..];
    } else if (cmd[0] == '#') {
        return 0;
    }

    cmd = std.mem.trim(u8, cmd, " \t\r");

    if (cmd.len == 0 or cmd.len > max_history_line) return 0;
    @memcpy(out[0..cmd.len], cmd);
    return cmd.len;
}

const hist_read_window: usize = 256 * 1024 - 1;

const LineSpan = struct { start: usize, end: usize };

fn histLoadFile(allocator: std.mem.Allocator, path: []const u8, budget: usize) void {
    if (budget == 0 or completionState.hist_count >= max_history) return;
    const io = std.Options.debug_io;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer file.close(io);

    // Newest entries live at the tail, so position the window at EOF - window.
    const fsize: u64 = if (file.stat(io) catch null) |st| st.size else 0;
    const read_off: u64 = if (fsize > hist_read_window) fsize - hist_read_window else 0;

    const file_buf = allocator.alloc(u8, hist_read_window) catch return;
    defer allocator.free(file_buf);
    const n_read = file.readPositionalAll(io, file_buf, read_off) catch return;
    if (n_read == 0) return;
    var text = file_buf[0..n_read];
    if (read_off > 0) {
        // Drop the cut-mid-line fragment at the window start; its real
        // content lives in the unread region before the window.
        const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return;
        text = text[nl + 1 ..];
    }

    // Only the trailing max_lines lines are eligible; consumers walk them
    // newest-first, so dropping the head keeps the freshest entries visible.
    const max_lines = max_history * 2;
    var spans: [max_lines]LineSpan = undefined;
    var total: usize = 0;

    var pos: usize = 0;
    while (pos < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        spans[total % max_lines] = .{ .start = pos, .end = end };
        total += 1;
        pos = end + 1;
    }

    var out_line: [max_history_line]u8 = undefined;

    // Hash set for O(1) duplicate detection, pre-populated with entries from
    // earlier histLoadFile calls in the same session.
    var seen = std.AutoHashMapUnmanaged(u64, void){};
    defer seen.deinit(allocator);
    for (0..completionState.hist_count) |di| {
        // Best-effort dedup set: OOM only allows a duplicate history entry.
        seen.put(allocator, std.hash.Wyhash.hash(0, histEntry(di)), {}) catch {};
    }

    // Walk newest -> oldest so the most recent distinct entries survive dedup
    // and any per-file budget cap.
    const limit = @min(budget, max_history - completionState.hist_count);
    const keep = @min(total, max_lines);
    var picked: [max_history]LineSpan = undefined;
    var picked_n: usize = 0;
    var li: usize = 0;
    while (li < keep and picked_n < limit) : (li += 1) {
        const ri = (total - 1 - li) % max_lines;
        const span = spans[ri];
        const len = histParseLine(text[span.start..span.end], &out_line);
        if (len == 0) continue;
        const h = std.hash.Wyhash.hash(0, out_line[0..len]);
        if (seen.contains(h)) continue;
        // Best-effort dedup: still keep the line if marking it fails.
        seen.put(allocator, h, {}) catch {};
        picked[picked_n] = span;
        picked_n += 1;
    }

    // Insert oldest -> newest: each histPrepend moves the entry to index 0,
    // so the newest picked line finishes at index 0.
    var pi: usize = picked_n;
    while (pi > 0) {
        pi -= 1;
        const span = picked[pi];
        const len = histParseLine(text[span.start..span.end], &out_line);
        if (len == 0) continue;
        _ = histPrepend(out_line[0..len]);
    }
}

const min_history_per_source: usize = 8;

pub fn loadHistory(allocator: std.mem.Allocator) void {
    completionState.is_hist_loaded = true;
    var path_buf: [history_path_buf_len]u8 = undefined;
    const home = std.mem.span(std.c.getenv("HOME") orelse return);

    const history_suffixes = [_][]const u8{ run_history_suffix, ".bash_history", ".zsh_history", ".local/share/fish/fish_history" };
    for (history_suffixes, 0..) |suffix, i| {
        const remaining_sources = history_suffixes.len - 1 - i;
        const reserve = remaining_sources * min_history_per_source;
        const budget = max_history -| completionState.hist_count -| reserve;
        if (budget == 0) continue;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ home, suffix }) catch {
            log.warn("prompt: history path for '{s}' exceeds {d} bytes; skipped", .{ suffix, history_path_buf_len });
            continue;
        };
        histLoadFile(allocator, path, budget);
    }
}

pub fn spawnCommand(cmd: []const u8) bool {
    spawn.executeShellCommand(cmd) catch |err| {
        log.err("prompt: spawn failed ({s}): {s}", .{ @errorName(err), cmd });
        return false;
    };
    _ = histPrepend(cmd);
    histAppendToFile(cmd);
    return true;
}
