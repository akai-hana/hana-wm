//! Generic ordered backend ladder shared by the slider controls.
//!
//! A control declares its backends in priority order and binds each one to
//! the same three operations: `read`, `write`, and an optional `secondary`
//! action (volume's mute toggle). The ladder latches ONE backend and routes
//! every direction through it, so reads and writes can never disagree about
//! which path is live. When the latched backend fails, the latch drops and
//! the same ordered walk selects the next backend that can answer and write;
//! a failed write falls back the same way. A backend may declare itself
//! read-only (brightness sysfs after a denied write): the walk prefers a
//! full read/write backend and only settles on a read-only one for display
//! when no writable backend exists.
//!
//! A total failure is negative-cached: the ladder waits `retry_ms` before
//! walking again, after `tolerance` consecutive misses (one by default). An
//! optional `early` hook may request a walk sooner (volume's daemon
//! reachability flip); it receives the failure and retry timestamps so the
//! control can apply its own pure policy.

const std = @import("std");

pub fn Ladder(comptime Reading: type) type {
    return struct {
        const Self = @This();

        pub const Backend = struct {
            /// Returns the current reading, or null when this backend cannot
            /// answer (missing tool/device, unparsable output, dead handle).
            read: *const fn () ?Reading,
            /// Applies `value`; false on any failure (including permission
            /// denial) so the ladder can fall through to the next backend.
            write: *const fn (Reading) bool,
            /// Optional right-click/action operation (volume mute toggle).
            secondary: ?*const fn (Reading) bool = null,
            /// Optional capability override: false marks this backend as a
            /// display-only fallback until its state is reset.
            writable: ?*const fn () bool = null,
            /// True when a commit is an in-process write (no subprocess).
            immediate: bool = false,
        };

        /// Backends in priority order. This is the control's fixed table.
        backends: []const Backend,
        /// The one latched backend; null until a read finds a path.
        active: ?*const Backend = null,
        failures: u8 = 0,
        failed_at_ms: i64 = 0,
        retry_at_ms: i64 = 0,
        /// Base cooldown after the ladder has exhausted its tolerance.
        retry_ms: i64,
        /// Consecutive total failures before the cooldown arms.
        tolerance: u8 = 1,
        /// Optional early-walk decision: (now, failed_at, retry_at) -> walk.
        early: ?*const fn (now: i64, failed_at_ms: i64, retry_at_ms: i64) bool = null,

        /// Clears the resolved path and backoff. Used on config/device change.
        pub fn reset(self: *Self) void {
            self.active = null;
            self.failures = 0;
            self.failed_at_ms = 0;
            self.retry_at_ms = 0;
        }

        /// Latches a backend directly (test seam / explicit selection).
        pub fn latch(self: *Self, backend: *const Backend) void {
            self.active = backend;
            self.failures = 0;
            self.failed_at_ms = 0;
            self.retry_at_ms = 0;
        }

        /// True while the active backend can accept writes. A null active
        /// path or a backend that declared itself read-only is not writable.
        pub fn writable(self: *const Self) bool {
            const backend = self.active orelse return false;
            if (backend.writable) |pred| return pred();
            return true;
        }

        /// True when the active backend's commits are in-process. A null or
        /// display-only latch has no immediate write path.
        pub fn isImmediate(self: *const Self) bool {
            const backend = self.active orelse return false;
            if (!isWritable(backend)) return false;
            return backend.immediate;
        }

        /// Refreshes through the latched backend, or walks the ladder when
        /// none is latched (or the latched one just failed). Returns null when
        /// no backend answers and the ladder is inside its cooldown.
        pub fn read(self: *Self, now: i64) ?Reading {
            if (self.active) |backend| {
                if (backend.read()) |reading| {
                    if (isWritable(backend)) {
                        self.noteSuccess();
                        return reading;
                    }
                    // A display-only latch stays useful, but it must not hide
                    // a writable backend that recovered: retry the ladder on
                    // the same failure schedule that eventually gives up on a
                    // dead module.
                    if (!self.canWalk(now)) return reading;
                    return self.walkRead(now, backend) orelse reading;
                }
                self.active = null;
                return self.walkRead(now, backend);
            }
            if (!self.canWalk(now)) return null;
            return self.walkRead(now, null);
        }

        /// Writes through the latched backend. On failure (or a read-only
        /// latch) the latch drops and the remaining backends are tried in
        /// priority order: each must be writable, answer a read, and accept
        /// the write before it is latched.
        pub fn write(self: *Self, value: Reading) bool {
            const failed = self.active orelse return false;
            if (isWritable(failed) and failed.write(value)) {
                self.noteSuccess();
                return true;
            }
            self.active = null;
            return self.walkWrite(failed, value);
        }

        /// Runs the secondary action through the latched backend, with the
        /// same fallback walk as `write`. A fallback receives the fresh
        /// reading from the backend it is about to act on, never the stale
        /// reading of the backend that just failed.
        pub fn secondary(self: *Self, value: Reading) bool {
            const failed = self.active orelse return false;
            if (isWritable(failed)) {
                // A writable backend without a secondary action is simply
                // inapplicable; keep its latch instead of walking.
                const action = failed.secondary orelse return false;
                if (action(value)) {
                    self.noteSuccess();
                    return true;
                }
            }
            self.active = null;
            return self.walkSecondary(failed);
        }

        fn isWritable(backend: *const Backend) bool {
            if (backend.writable) |pred| return pred();
            return true;
        }

        fn walkRead(self: *Self, now: i64, skip: ?*const Backend) ?Reading {
            var read_only: ?*const Backend = null;
            var read_only_value: ?Reading = null;
            for (self.backends) |*backend| {
                if (skip) |s| if (s == backend) continue;
                const reading = backend.read() orelse continue;
                if (!isWritable(backend)) {
                    if (read_only == null) {
                        read_only = backend;
                        read_only_value = reading;
                    }
                    continue;
                }
                self.active = backend;
                self.noteSuccess();
                return reading;
            }
            if (read_only) |backend| {
                self.active = backend;
                // A read-only backend proves display data, not a live writable
                // path. Treat it as a miss so the retry deadline bounds how
                // often we look for a writable replacement.
                self.noteFailure(now);
                return read_only_value;
            }
            self.noteFailure(now);
            return null;
        }

        fn walkWrite(self: *Self, skip: *const Backend, value: Reading) bool {
            for (self.backends) |*backend| {
                if (backend == skip) continue;
                if (!isWritable(backend)) continue;
                _ = backend.read() orelse continue;
                if (backend.write(value)) {
                    self.active = backend;
                    self.noteSuccess();
                    return true;
                }
            }
            return false;
        }

        fn walkSecondary(self: *Self, skip: *const Backend) bool {
            for (self.backends) |*backend| {
                if (backend == skip) continue;
                if (!isWritable(backend)) continue;
                const reading = backend.read() orelse continue;
                const action = backend.secondary orelse continue;
                if (action(reading)) {
                    self.active = backend;
                    self.noteSuccess();
                    return true;
                }
            }
            return false;
        }

        fn noteSuccess(self: *Self) void {
            self.failures = 0;
            self.failed_at_ms = 0;
            self.retry_at_ms = 0;
        }

        fn noteFailure(self: *Self, now: i64) void {
            if (self.failures < std.math.maxInt(u8)) self.failures += 1;
            self.failed_at_ms = now;
            if (self.failures >= self.tolerance) {
                self.retry_at_ms = now + self.retry_ms;
            } else {
                self.retry_at_ms = 0;
            }
        }

        fn canWalk(self: *Self, now: i64) bool {
            if (self.retry_at_ms == 0 or now >= self.retry_at_ms) return true;
            if (self.early) |early| {
                if (early(now, self.failed_at_ms, self.retry_at_ms)) {
                    self.failures = 0;
                    self.retry_at_ms = 0;
                    return true;
                }
            }
            return false;
        }
    };
}
