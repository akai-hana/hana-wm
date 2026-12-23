//! Bench timing sink: appends timing lines to `.zig-cache/bench/timings.txt`.
//!
//! Why a file and not stderr: Zig's test protocol treats any stderr output as
//! a failed command, so printing timings would make `zig build test
//! -Dbench=true` exit non-zero on a passing suite. Writing here keeps the
//! numbers and leaves the exit green. Best-effort by design: recording a
//! timing must never fail a test, so every I/O error is swallowed.

const std = @import("std");

/// One handle for the whole test process: `createFile` has no append mode and
/// starts at offset 0, so a fresh handle per call would overwrite the previous
/// record. `build.zig` runs each test binary in parallel, all appending here,
/// so each record re-seeks to EOF under an exclusive lock before writing.
/// The fd is intentionally never closed; the process is short-lived and the
/// test protocol offers no teardown hook.
var bench_file: ?std.Io.File = null;

pub fn benchLog(comptime fmt: []const u8, args: anytype) void {
    const io = std.testing.io;
    if (bench_file == null) {
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, ".zig-cache/bench") catch return;
        bench_file = cwd.createFile(io, ".zig-cache/bench/timings.txt", .{
            .truncate = false,
            .permissions = @fromBackingInt(@intCast(0o644)),
        }) catch return;
    }
    // Append a newline only if the caller's format does not already end in
    // one; adding a second would leave a blank line between records.
    var buf: [512]u8 = undefined;
    const with_nl = comptime if (std.mem.endsWith(u8, fmt, "\n")) fmt else fmt ++ "\n";
    const line = std.fmt.bufPrint(&buf, with_nl, args) catch return;
    const f = bench_file orelse return;
    // Lock across seek-then-write so parallel test binaries cannot interleave
    // between them. CreateFile leaves the handle at start-of-file, so seek to
    // EOF before every record (Linux-only test harness uses the raw lseek).
    var locked = false;
    if (f.lock(io, .exclusive)) {
        locked = true;
    } else |_| {}
    defer if (locked) f.unlock(io);
    if (@import("builtin").os.tag == .linux) {
        _ = std.os.linux.lseek(f.handle, 0, std.os.linux.SEEK.END);
    }
    f.writeStreamingAll(io, line) catch return;
}
