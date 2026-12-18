//! The prompt's completion provider: the sorted `$PATH` executable table,
//! the ghost-completion suffix, and the run-history ring (newest first,
//! persisted append-only under `$HOME`). The in-memory state lives in this
//! module's fixed globals so hot lookups never allocate; history loading is
//! the one allocating path (a bounded tail-read buffer plus a dedup map per
//! file). The package core (`prompt.zig`) owns activation and key routing.

const std = @import("std");

const log = std.log.scoped(.completion);
const spawn = @import("spawn");
const fallback = @import("fallback");
const snapshot = @import("snapshot");
const editor = @import("editor");

const max_completions: usize = 1024;
const max_completion_len: usize = 64;
const max_history: usize = 128;
const max_history_line: usize = editor.default_max_input;
// History-file path scratch size (HOME + suffix); shared by the append and
// load paths so the two buffers can't drift apart.
const history_path_buf_len = 512;

/// drun history path relative to $HOME; shared by the append and the
/// load-order list so both spell the same file.
const run_history_suffix = ".local/share/drun/history";

const CompState = struct {
    // Completion table: `max_completions` fixed 65-byte zero-terminated slots,
    // embedded in the global so no allocation/partial-OOM bookkeeping exists.
    // `comp_count` is the live length; slots beyond it are stale.
    comp_names: [max_completions][max_completion_len + 1:0]u8 = @splat(@splat(0)),
    comp_count: usize = 0,

    // Ghost text: the completion suffix shown dimmed after the cursor.
    ghost_buf: [max_completion_len:0]u8 = @splat(0),
    ghost_len: usize = 0,

    hist_entries: [max_history][max_history_line + 1:0]u8 = @splat(@splat(0)),
    hist_count: usize = 0,
    hist_head: usize = 0,
    is_hist_loaded: bool = false,
    // Tracks whether the $PATH scan has run at all, separate from comp_count:
    // a legitimately empty result leaves comp_count at 0, and gating on that
    // would re-scan $PATH on every activation.
    is_completions_loaded: bool = false,
};

var g: CompState = .{};

/// The current ghost-completion suffix (empty when none). The slice aliases
/// this module's storage and is valid until the next table or history
/// rebuild -- the lifetime the caller's buffer already had.
pub fn ghost() []const u8 {
    return g.ghost_buf[0..g.ghost_len];
}

/// Clears the ghost suffix (prompt activation resets it).
pub fn clearGhost() void {
    g.ghost_len = 0;
}

/// True once the `$PATH` scan has been ATTEMPTED (a legitimately
/// empty result still counts), so activation never re-scans.
pub fn isCompletionsLoaded() bool {
    return g.is_completions_loaded;
}

/// True once the history files have been loaded, so activation
/// never re-reads them.
pub fn isHistLoaded() bool {
    return g.is_hist_loaded;
}

/// Scan every directory in $PATH and collect executable names into the static
/// completion table. Called once on first activation.
pub fn loadCompletions() void {
    g.comp_count = 0;
    // Mark attempted up front: a missing $PATH or an empty result must not
    // re-trigger the scan on the next activation.
    g.is_completions_loaded = true;
    const path_env_ptr = std.c.getenv("PATH") orelse return;
    const path_env = std.mem.span(path_env_ptr);

    const io = std.Options.debug_io;

    var dir_it = fallback.dirIterator(path_env);
    outer: while (dir_it.next()) |dir_path| {
        // `cwd()` keeps a relative $PATH entry relative; an absolute entry is
        // opened as-is. A missing or unreadable directory is simply skipped.
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var entries = dir.iterate();
        while (entries.next(io) catch null) |entry| {
            // `unknown` (a filesystem without d_type) stays a candidate: it
            // rules out only "obviously not a plain file"; the executable
            // probe inside isRunnableFile is the real test.
            if (entry.kind != .unknown and entry.kind != .file and entry.kind != .sym_link) continue;
            if (!isRunnableFile(dir_path, entry.name)) continue;
            if (offerCompletion(entry.name)) break :outer;
        }
    }

    // Sort for O(log n) binary search in updateGhost.
    const entries = g.comp_names[0..g.comp_count];
    std.sort.pdq([max_completion_len + 1:0]u8, entries, {}, struct {
        fn lt(_: void, a: [max_completion_len + 1:0]u8, b: [max_completion_len + 1:0]u8) bool {
            return std.mem.order(u8, std.mem.sliceTo(&a, 0), std.mem.sliceTo(&b, 0)) == .lt;
        }
    }.lt);
}

/// True when `name` under `dir_path` is an executable regular file, so it can
/// be offered as a command completion. Filters empty/oversized/dot-prefixed
/// names and probes the joined path.
fn isRunnableFile(dir_path: []const u8, name: []const u8) bool {
    if (name.len == 0 or name.len > max_completion_len) return false;
    if (name[0] == '.') return false;

    var full_path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    return fallback.exeInDir(&full_path_buf, dir_path, name);
}

/// Stores `name` into the next completion slot. Returns true when the table is
/// full and the $PATH scan should stop.
fn offerCompletion(name: []const u8) bool {
    const slot = &g.comp_names[g.comp_count];
    @memcpy(slot[0..name.len], name);
    slot[name.len] = 0;
    g.comp_count += 1;
    return g.comp_count >= max_completions;
}

/// Binary searches the sorted completion table for the first entry >= `prefix`.
/// Returns the insertion index (0..comp_count); existence is an eql() at the
/// returned index, inlined at the call site.
fn compLowerBound(prefix: []const u8) usize {
    var lo: usize = 0;
    var hi: usize = g.comp_count;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.order(u8, compName(mid), prefix) == .lt) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn compName(i: usize) []const u8 {
    return std.mem.sliceTo(&g.comp_names[i], 0);
}

fn histEntry(i: usize) []const u8 {
    return std.mem.sliceTo(&g.hist_entries[(g.hist_head + i) % max_history], 0);
}

/// Clamps `suffix` into g.ghost_buf/g.ghost_len.  Shared by both updateGhost
/// branches, which only differ in how they find the match.
inline fn setGhost(suffix: []const u8) void {
    const n = @min(suffix.len, max_completion_len);
    @memcpy(g.ghost_buf[0..n], suffix[0..n]);
    g.ghost_len = n;
}

/// The word under the cursor: the buffer up to the cursor, back to the last
/// space, as {token, byte offset of the token's first byte}.
///
/// Word-at-cursor is what the completion sources need: they match a token,
/// not a prefix of a line. `cursor` is passed rather than read so the split
/// is a pure function of (buffer, cursor), testable without module state.
const WordAtCursor = struct {
    token: []const u8,
    /// Byte offset of `token` within the buffer it came from.
    start: usize,
};

pub fn wordAtCursor(buf: []const u8, cursor: usize) WordAtCursor {
    const upto = buf[0..@min(cursor, buf.len)];
    const start = if (std.mem.lastIndexOfScalar(u8, upto, ' ')) |i| i + 1 else 0;
    return .{ .token = upto[start..], .start = start };
}

/// Where a candidate match comes from.
///
/// The two sources need different lookups -- one walks a ring newest first,
/// the other binary-searches a sorted table -- but they are the same QUESTION
/// ("what extends this token?"), and a union keeps the priority order in one
/// place instead of two loops kept in sync by hand.
pub const CompletionSource = enum {
    /// The history ring, newest entry first: what the user actually ran
    /// before, which outranks anything merely installed.
    history,
    /// The sorted executable table, lower-bounded to the first entry >=
    /// `token`. The first entry past the bound that starts with the token and
    /// is longer IS the lexicographically first match, since the table is
    /// sorted (not necessarily the shortest extension).
    executables,
};

/// Ghost for `token` from `source`, or null when that source has no
/// completion. The suffix only: `setGhost` receives text to APPEND to what is
/// already typed. Returned slices point into the module's own storage (the
/// ring and comp table), valid until the next table or history rebuild.
fn completeToken(token: []const u8, source: CompletionSource) ?[]const u8 {
    if (token.len == 0) return null;
    return switch (source) {
        .history => completeFromHistory(token),
        .executables => completeFromExecutables(token),
    };
}

/// Completion suffix from one history entry, or null when it cannot extend
/// `token`. Pure, so the "match the token under the cursor, not the entry's
/// first word" rule is pinned without the module's global ring.
pub fn historyCompletion(token: []const u8, entry: []const u8) ?[]const u8 {
    if (token.len == 0 or entry.len == 0) return null;
    // Match the token under the CURSOR, not the entry's first word: a
    // multi-word history line completes its last-word continuation, so
    // "git ch" can complete from "git checkout".
    const target = wordAtCursor(entry, entry.len).token;
    if (target.len <= token.len) return null;
    if (!std.mem.startsWith(u8, target, token)) return null;
    // `target` is already split at the last space, so the rest of the token
    // is the completion suffix.
    const rest = target[token.len..];
    return if (rest.len == 0) null else rest;
}

fn completeFromHistory(token: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < g.hist_count) : (i += 1) {
        if (historyCompletion(token, histEntry(i))) |tail| return tail;
    }
    return null;
}

fn completeFromExecutables(token: []const u8) ?[]const u8 {
    var i: usize = compLowerBound(token);
    while (i < g.comp_count) : (i += 1) {
        const name = compName(i);
        if (!std.mem.startsWith(u8, name, token)) return null; // past all matches
        if (name.len <= token.len) continue; // exact match, not a completion
        return name[token.len..];
    }
    return null;
}

/// Recompute the ghost-text suggestion based on the current buffer.
/// Priority: history (newest first) -> any executable match.
/// INSERT mode only, and only with the cursor at the end of the buffer: a
/// ghost is a suggestion about text about to be appended, which a mid-buffer
/// cursor has no room for. `vim_state` is the package core's editor state.
pub fn updateGhost(vim_state: *const editor.EditorState) void {
    g.ghost_len = 0;

    if (vim_state.mode != .insert or vim_state.len == 0 or
        vim_state.cursor != vim_state.len) return;

    // The token under the cursor, so an ARGUMENT completes. The cost of the
    // scan is nil because the buffer is at most `max_input` (256) bytes and
    // every candidate lookup below reads it anyway.
    const word = wordAtCursor(vim_state.buf[0..vim_state.len], vim_state.len);
    if (word.token.len == 0) return;

    for ([_]CompletionSource{ .history, .executables }) |source| {
        if (completeToken(word.token, source)) |suffix| {
            setGhost(suffix);
            return;
        }
    }
}

/// Prepend `cmd` to the in-memory history ring (newest at index 0), shifting
/// entries right by one slot. Returns true when the entry was inserted;
/// empty, oversized, and consecutive-duplicate commands are no-ops.
fn histPrepend(cmd: []const u8) bool {
    if (cmd.len == 0 or cmd.len > max_history_line) return false;
    // Skip consecutive duplicates (shell convention): when the newest entry
    // already equals this command, re-running it must not stack the ring.
    if (g.hist_count > 0 and std.mem.eql(u8, histEntry(0), cmd)) return false;

    g.hist_head = if (g.hist_head == 0) max_history - 1 else g.hist_head - 1;
    const slot = &g.hist_entries[g.hist_head];
    @memcpy(slot[0..cmd.len], cmd);
    slot[cmd.len] = 0;
    if (g.hist_count < max_history) g.hist_count += 1;
    return true;
}

fn histAppendToFile(cmd: []const u8) void {
    if (cmd.len == 0) return;
    const home = std.mem.span(std.c.getenv("HOME") orelse {
        log.warn("prompt: HOME unset; command history not persisted", .{});
        return;
    });

    var path_buf: [history_path_buf_len]u8 = undefined;
    const file_path = std.fmt.bufPrint(
        &path_buf,
        "{s}/{s}",
        .{ home, run_history_suffix },
    ) catch {
        log.warn("prompt: history path exceeds {d} bytes; not persisted", .{history_path_buf_len});
        return;
    };

    const io = std.Options.debug_io;
    const parent = std.fs.path.dirname(file_path) orelse return;
    _ = std.Io.Dir.cwd().createDirPathStatus(
        io,
        parent,
        @fromBackingInt(@intCast(0o700)),
    ) catch |err| {
        log.warn("prompt: could not create history directory ({s}): {s}", .{ @errorName(err), parent });
        return;
    };

    // `truncate = false` appends: the create options have no append flag,
    // so the write offset comes from the current end of file.
    var file = std.Io.Dir.cwd().createFile(io, file_path, .{
        .truncate = false,
        .permissions = @fromBackingInt(@intCast(snapshot.restricted_file_mode)),
    }) catch |err| {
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

/// Parse one line from a shell history file into `out`, returning its length
/// (0 to skip).  Understands fish `"- cmd: ..."`, zsh `": <ts>:<elapsed>;..."` or
/// bare lines, and bash/run bare lines (`#` timestamp markers skipped).
fn histParseLine(line: []const u8, out: []u8) usize {
    if (line.len == 0) return 0;

    var cmd = line;

    if (std.mem.startsWith(u8, cmd, "- cmd: ")) {
        cmd = cmd["- cmd: ".len..];
    } else if (cmd.len > 2 and cmd[0] == ':' and cmd[1] == ' ') {
        if (std.mem.indexOfScalar(u8, cmd, ';')) |semi| {
            cmd = cmd[semi + 1 ..];
        }
    } else if (cmd[0] == '#') {
        return 0;
    }

    cmd = std.mem.trim(u8, cmd, " \t\r");

    if (cmd.len == 0 or cmd.len > max_history_line) return 0;
    @memcpy(out[0..cmd.len], cmd);
    return cmd.len;
}

/// Fixed byte window read from a history file's tail: an overgrown
/// file must not push its newest entries out of reach of one bounded read.
const hist_read_window: usize = 256 * 1024 - 1;

/// Load the newest `budget` distinct entries from `path` into the in-memory
/// ring. Entries are picked newest-first (so dedup keeps the most recent
/// occurrence), then inserted oldest-first so `histPrepend` leaves the newest
/// entry at index 0.
/// One history-file line's span into the read window: written together
/// on every scan step, read together when the line is consumed.
const LineSpan = struct { start: usize, end: usize };

fn histLoadFile(allocator: std.mem.Allocator, path: []const u8, budget: usize) void {
    if (budget == 0 or g.hist_count >= max_history) return;
    const io = std.Options.debug_io;
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer file.close(io);

    // History semantics want the NEWEST entries, which live at the file's
    // tail. Position the read window at EOF - window so an overgrown file
    // can't push recent entries out of the fixed read.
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

    // Only the trailing max_lines lines are eligible: history consumers walk
    // them newest-first, so dropping the head of an overgrown file keeps the
    // freshest entries visible. The spans live in a ring indexed modulo
    // max_lines.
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

    // Build a hash set of already-loaded entries so duplicate detection is O(1)
    // instead of O(n^2).  Pre-populate with any entries that were prepended by
    // earlier histLoadFile calls in the same session.
    var seen = std.AutoHashMapUnmanaged(u64, void){};
    defer seen.deinit(allocator);
    for (0..g.hist_count) |di| {
        seen.put(allocator, std.hash.Wyhash.hash(0, histEntry(di)), {}) catch {};
    }

    // Walk newest -> oldest so the most recent distinct entries survive dedup
    // and any per-file budget cap.
    const limit = @min(budget, max_history - g.hist_count);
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

/// Minimum slots reserved for each later history source so one overgrown file
/// (typically the never-rotated run-history file) cannot starve the shells.
const min_history_per_source: usize = 8;

/// Load history from run -> bash -> zsh -> fish (load order).
/// Because `histPrepend()` inserts at index 0, later files end up with the
/// highest suggestion priority in `updateGhost`.
pub fn loadHistory(allocator: std.mem.Allocator) void {
    g.is_hist_loaded = true;
    var path_buf: [history_path_buf_len]u8 = undefined;
    const home = std.mem.span(std.c.getenv("HOME") orelse return);

    const history_suffixes = [_][]const u8{
        run_history_suffix,
        ".bash_history",
        ".zsh_history",
        ".local/share/fish/fish_history",
    };
    for (history_suffixes, 0..) |suffix, i| {
        const remaining_sources = history_suffixes.len - 1 - i;
        const reserve = remaining_sources * min_history_per_source;
        const budget = max_history -| g.hist_count -| reserve;
        if (budget == 0) continue;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ home, suffix }) catch {
            log.warn("prompt: history path for '{s}' exceeds {d} bytes; skipped", .{ suffix, history_path_buf_len });
            continue;
        };
        histLoadFile(allocator, path, budget);
    }
}

/// Records the command in the run-history ring and file on success, then hands
/// the exec to the global spawn facility (core/process/spawn.zig):
/// WM-as-subreaper with a spawn-report pipe, plus workspace routing for any
/// window the command opens (spawn-crossing suppression: it lands where the
/// prompt was invoked). Returns false when the spawn failed; failed commands
/// are not recorded in history.
pub fn spawnCommand(cmd: []const u8) bool {
    spawn.executeShellCommand(cmd) catch |err| {
        log.err("prompt: spawn failed ({s}): {s}", .{ @errorName(err), cmd });
        return false;
    };
    _ = histPrepend(cmd);
    histAppendToFile(cmd);
    return true;
}
