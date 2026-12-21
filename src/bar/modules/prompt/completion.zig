//! The prompt's completion provider: the sorted `$PATH` executable table, the
//! ghost suffix, and the run-history ring (newest first, append-only under
//! `$HOME`). Fixed globals keep hot lookups allocation-free; only history
//! loading allocates (one bounded tail read plus a dedup set).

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

/// drun history path relative to $HOME, shared by append and load.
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

var g: CompState = .{};

/// The current ghost suffix (empty when none); valid until the next table or
/// history rebuild.
pub fn ghost() []const u8 {
    return g.ghost_buf[0..g.ghost_len];
}

pub fn clearGhost() void {
    g.ghost_len = 0;
}

/// True once the `$PATH` scan has been attempted (an empty result counts).
pub fn isCompletionsLoaded() bool {
    return g.is_completions_loaded;
}

/// True once the history files have been loaded.
pub fn isHistLoaded() bool {
    return g.is_hist_loaded;
}

/// Scan every `$PATH` directory for executable names. Called once on first
/// activation.
pub fn loadCompletions() void {
    g.comp_count = 0;
    // Mark attempted up front so a missing $PATH never re-triggers the scan.
    g.is_completions_loaded = true;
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
    const entries = g.comp_names[0..g.comp_count];
    std.sort.pdq([max_completion_len + 1:0]u8, entries, {}, struct {
        fn lt(_: void, a: [max_completion_len + 1:0]u8, b: [max_completion_len + 1:0]u8) bool {
            return std.mem.order(u8, std.mem.sliceTo(&a, 0), std.mem.sliceTo(&b, 0)) == .lt;
        }
    }.lt);
}

/// True when `name` under `dir_path` is an executable regular file.
fn isRunnableFile(dir_path: []const u8, name: []const u8) bool {
    if (name.len == 0 or name.len > max_completion_len) return false;
    if (name[0] == '.') return false;

    var full_path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    return fallback.exeInDir(&full_path_buf, dir_path, name);
}

/// Stores `name` into the next slot. Returns true when the table is full and
/// the scan should stop.
fn offerCompletion(name: []const u8) bool {
    const slot = &g.comp_names[g.comp_count];
    @memcpy(slot[0..name.len], name);
    slot[name.len] = 0;
    g.comp_count += 1;
    return g.comp_count >= max_completions;
}

/// First index whose entry is `>= prefix`; existence is an eql() there.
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

/// Clamps `suffix` into g.ghost_buf/g.ghost_len.
inline fn setGhost(suffix: []const u8) void {
    const n = @min(suffix.len, max_completion_len);
    @memcpy(g.ghost_buf[0..n], suffix[0..n]);
    g.ghost_len = n;
}

/// The word under the cursor: the buffer up to the cursor, back to the last
/// space, as {token, byte offset of the token's first byte}.
const WordAtCursor = struct {
    token: []const u8,
    start: usize,
};

pub fn wordAtCursor(buf: []const u8, cursor: usize) WordAtCursor {
    const upto = buf[0..@min(cursor, buf.len)];
    const start = if (std.mem.lastIndexOfScalar(u8, upto, ' ')) |i| i + 1 else 0;
    return .{ .token = upto[start..], .start = start };
}

/// Where a candidate match comes from. History outranks executables.
pub const CompletionSource = enum {
    /// The history ring, newest entry first.
    history,
    /// The sorted executable table, lower-bounded to the first entry >= token.
    executables,
};

/// Ghost suffix for `token` from `source`, or null when none. Returned slices
/// alias module storage until the next table or history rebuild.
fn completeToken(token: []const u8, source: CompletionSource) ?[]const u8 {
    if (token.len == 0) return null;
    return switch (source) {
        .history => completeFromHistory(token),
        .executables => completeFromExecutables(token),
    };
}

/// Completion suffix from one history entry, or null when it cannot extend
/// `token`. Matches the token under the CURSOR, not the entry's first word, so
/// "git ch" completes from "git checkout".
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

/// Recompute the ghost-text suggestion for `buf`/`cursor`.
/// Priority: history (newest first) -> any executable match.
/// Insert mode only, and only with the cursor at the end of the buffer: a
/// ghost is a suggestion about text about to be appended.
pub fn updateGhost(is_insert: bool, buf: []const u8, cursor: usize) void {
    g.ghost_len = 0;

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

/// Prepend `cmd` to the in-memory ring (newest at index 0). Empty, oversized
/// and consecutive-duplicate commands are rejected.
fn histPrepend(cmd: []const u8) bool {
    if (cmd.len == 0 or cmd.len > max_history_line) return false;
    // Shell convention: re-running the newest command must not stack the ring.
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

    // `truncate = false` appends: there is no append flag, so the write offset
    // comes from the current end of file.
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
/// (0 to skip). Understands fish `"- cmd: ..."`, zsh `": <ts>:<elapsed>;..."`
/// and bare lines; bash `#` timestamp markers are skipped.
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

/// Fixed tail-read window, so an overgrown file cannot push its newest entries
/// out of reach of one bounded read.
const hist_read_window: usize = 256 * 1024 - 1;

/// One history-file line's span into the read window.
const LineSpan = struct { start: usize, end: usize };

/// Load the newest `budget` distinct entries from `path` into the ring: picked
/// newest-first (dedup keeps the most recent occurrence), inserted oldest-first
/// so `histPrepend` leaves the newest at index 0.
fn histLoadFile(allocator: std.mem.Allocator, path: []const u8, budget: usize) void {
    if (budget == 0 or g.hist_count >= max_history) return;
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

/// Minimum slots reserved for each later history source, so one overgrown file
/// cannot starve the shells.
const min_history_per_source: usize = 8;

/// Load history from run -> bash -> zsh -> fish. Later files end up with the
/// highest suggestion priority because each is prepended at index 0.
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

/// Records the command in the ring and history file, then hands the exec to
/// the global spawn facility. Returns false when the spawn failed; failed
/// commands are not recorded.
pub fn spawnCommand(cmd: []const u8) bool {
    spawn.executeShellCommand(cmd) catch |err| {
        log.err("prompt: spawn failed ({s}): {s}", .{ @errorName(err), cmd });
        return false;
    };
    _ = histPrepend(cmd);
    histAppendToFile(cmd);
    return true;
}
