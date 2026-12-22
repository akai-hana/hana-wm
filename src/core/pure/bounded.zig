//! Bounded, allocation-free collections with fixed capacity (linear lists and insertion-ordered key/value stores).

const std = @import("std");

const log = std.log.scoped(.bounded);

pub fn BoundedList(comptime T: type, comptime capacity: usize) type {
    return struct {
        items: [capacity]T = undefined,
        len: usize = 0,

        var overflow_reported: bool = false;

        const Self = @This();

        pub fn slice(self: *Self) []T {
            return self.items[0..self.len];
        }

        pub fn constSlice(self: *const Self) []const T {
            return self.items[0..self.len];
        }

        pub fn indexOfByIdField(self: *const Self, comptime field_name: std.meta.FieldEnum(T), id: u32) ?usize {
            for (self.items[0..self.len], 0..) |item, i| {
                if (@field(item, @tagName(field_name)) == id) return i;
            }
            return null;
        }

        pub fn indexOfScalar(self: *const Self, scalar: T) ?usize {
            for (self.items[0..self.len], 0..) |item, i| {
                if (item == scalar) return i;
            }
            return null;
        }

        pub fn append(self: *Self, item: T) bool {
            if (self.len >= capacity) {
                // Unconditional (not `runtime_safety`-gated): a dropped
                // element is real protection in the shipped ReleaseFast
                // build, not a debug nicety. Latched once per list type so a
                // hot retry loop cannot flood the log.
                if (!overflow_reported) {
                    overflow_reported = true;
                    log.warn("BoundedList({s}) overflow: capacity={d}; element dropped, further overflows silent", .{ @typeName(T), capacity });
                }
                return false;
            }
            self.items[self.len] = item;
            self.len += 1;
            return true;
        }

        pub fn swapRemove(self: *Self, i: usize) void {
            self.len -= 1;
            self.items[i] = self.items[self.len];
        }

        pub fn orderedRemove(self: *Self, i: usize) void {
            self.len -= 1;
            std.mem.copyForwards(T, self.items[i..self.len], self.items[i + 1 .. self.len + 1]);
        }

        pub fn pushFrontEvictingTail(self: *Self, item: T) bool {
            if (capacity == 0) return false;
            if (self.len < capacity) self.len += 1;
            // One shift moves every retained entry right by one and drops the
            // old tail in place when full.
            std.mem.copyBackwards(T, self.items[1..self.len], self.items[0 .. self.len - 1]);
            self.items[0] = item;
            return true;
        }

        pub fn removeWhere(self: *Self, context: anytype, comptime match: fn (@TypeOf(context), T) bool) bool {
            for (self.items[0..self.len], 0..) |item, i| {
                if (match(context, item)) {
                    self.orderedRemove(i);
                    return true;
                }
            }
            return false;
        }

        pub fn removeById(self: *Self, comptime field_name: std.meta.FieldEnum(T), id: u32) bool {
            return self.removeWhere(id, struct {
                fn match(key: u32, item: T) bool {
                    return @field(item, @tagName(field_name)) == key;
                }
            }.match);
        }

        pub fn removeValue(self: *Self, v: T) bool {
            const i = self.indexOfScalar(v) orelse return false;
            self.orderedRemove(i);
            return true;
        }

        pub fn insert(self: *Self, i: usize, item: T) bool {
            if (self.len >= capacity) return false;
            const idx = @min(i, self.len);
            self.len += 1;
            std.mem.copyBackwards(T, self.items[idx + 1 .. self.len], self.items[idx .. self.len - 1]);
            self.items[idx] = item;
            return true;
        }

        pub fn clear(self: *Self) void {
            self.len = 0;
        }
    };
}

pub fn Store(comptime K: type, comptime V: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();

        keys: [capacity]K = undefined,
        vals: [capacity]V = undefined,
        len: usize = 0,

        fn exactAt(self: *const Self, k: K) ?usize {
            const pos = self.lowerBound(k);
            if (pos < self.len and self.keys[pos] == k) return pos;
            return null;
        }

        fn lowerBound(self: *const Self, k: K) usize {
            var lo: usize = 0;
            var hi: usize = self.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.keys[mid] < k) lo = mid + 1 else hi = mid;
            }
            return lo;
        }

        pub fn getPtr(self: *Self, k: K) ?*V {
            if (self.exactAt(k)) |i| return &self.vals[i];
            return null;
        }

        pub fn get(self: *const Self, k: K) ?V {
            if (self.exactAt(k)) |i| return self.vals[i];
            return null;
        }

        pub fn has(self: *const Self, k: K) bool {
            return self.exactAt(k) != null;
        }

        pub fn put(self: *Self, k: K, v: V) error{CapacityFull}!*V {
            // One lowerBound for both the in-place update and the insertion
            // position (exactAt would re-scan after the miss).
            const pos = self.lowerBound(k);
            if (pos < self.len and self.keys[pos] == k) {
                self.vals[pos] = v;
                return &self.vals[pos];
            }
            if (self.len == capacity) return error.CapacityFull;
            std.mem.copyBackwards(K, self.keys[pos + 1 .. self.len + 1], self.keys[pos..self.len]);
            std.mem.copyBackwards(V, self.vals[pos + 1 .. self.len + 1], self.vals[pos..self.len]);
            self.keys[pos] = k;
            self.vals[pos] = v;
            self.len += 1;
            return &self.vals[pos];
        }

        pub fn remove(self: *Self, k: K) bool {
            if (self.exactAt(k)) |i| {
                const last = self.len - 1;
                std.mem.copyForwards(K, self.keys[i..last], self.keys[i + 1 .. self.len]);
                std.mem.copyForwards(V, self.vals[i..last], self.vals[i + 1 .. self.len]);
                self.len = last;
                return true;
            }
            return false;
        }

        pub const Item = struct { key: K, val: *const V };

        pub const Iterator = struct {
            store: *const Self,
            pos: usize = 0,
            pub fn next(self: *Iterator) ?Item {
                if (self.pos >= self.store.len) return null;
                const i = self.pos;
                self.pos += 1;
                return .{ .key = self.store.keys[i], .val = &self.store.vals[i] };
            }
        };
        pub fn iterator(self: *const Self) Iterator {
            return .{ .store = self };
        }

        pub fn at(self: *const Self, seq: usize) Item {
            std.debug.assert(self.len > 0);
            const idx = @min(seq, self.len -| 1);
            return .{ .key = self.keys[idx], .val = &self.vals[idx] };
        }

        pub fn count(self: *const Self) usize {
            return self.len;
        }

        pub inline fn indexOf(self: *const Self, k: K) ?usize {
            return self.exactAt(k);
        }
    };
}
