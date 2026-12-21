//! Tests for the slider shell's `/bin/sh` capture runner.
//!
//! The deadline test uses the injected-budget seam so the suite does not pay
//! the production 3s budget.

// build-gate: seg_slider

const std = @import("std");
const core = @import("core");
const shell = @import("bar.shell");

test "runOut captures stdout and trims trailing whitespace" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("hello", shell.runOut("printf 'hello\\n'", &buf));
}

test "runOut returns empty when the command prints nothing" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", shell.runOut("true", &buf));
}

test "runOut drains output larger than the pipe and keeps the leading bytes" {
    // 100 KiB exceeds a typical pipe buffer; without the scratch-drain loop
    // the child would block mid-write and this would hang until the deadline.
    var buf: [64]u8 = undefined;
    const out = shell.runOut("head -c 100000 /dev/zero | tr '\\0' 'a'", &buf);
    try std.testing.expectEqual(@as(usize, 64), out.len);
    try std.testing.expect(std.mem.allEqual(u8, out, 'a'));
}

test "runOk is true iff the command exits 0" {
    try std.testing.expect(shell.runOk("true"));
    try std.testing.expect(!shell.runOk("false"));
}

test "runOk reports a missing binary as not-ok" {
    // execvp fails in the child -> exit 127; the runner must reap that as a
    // completed run, not hang waiting for a process that already exited.
    //
    // The missing command is named INSIDE `sh -c`, so the failure comes from
    // the shell, not from execvp: `sh` writes its own "not found" diagnostic
    // to inherited stderr and then exits 127. Production deliberately leaves
    // that stderr inherited (a control command's diagnostics belong on the
    // terminal, exactly as `popen` left them), so the runner still reaps a
    // clean 127 -- but a test must not leak ANY stderr, because the build
    // runner treats stderr from a passing test as a failed command (see the
    // `bench` step note in build.zig). Grouping the command under
    // `{ ...; }` and redirecting the GROUP's stderr to the pipe captures the
    // shell's diagnostic, so nothing reaches the terminal; the child's exit
    // status is unchanged, which is what this test pins.
    try std.testing.expect(!shell.runOk("{ /nonexistent-binary-definitely; } 2>&1"));
}

test "an expired deadline SIGKILLs the child instead of waiting it out" {
    // Regression guard for the popen hang: a `sleep 5` helper with a 150ms
    // budget must come back with empty output well before the child's 5s.
    var buf: [256]u8 = undefined;
    const t0 = core.realtimeMs();
    const out = shell.runOutFor("sleep 5", &buf, 150);
    const elapsed = core.realtimeMs() - t0;
    try std.testing.expectEqualStrings("", out);
    try std.testing.expect(elapsed < 3000);
}
