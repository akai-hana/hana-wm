//! Fixed-capacity, allocation-free open-addressed map keyed by u32 window ID.
//! O(1) expected lookup/insert under fixed capacity; uses tombstones with
//! in-place rehash on fill. XCB-free.
//!
//! Pointer stability: `getPtr` and iterator values point into the slot array.
//! They stay valid across `get` and overwrites of an existing key, but `remove`
//! invalidates the removed entry and a new-key `put` that triggers `rehash`
//! relocates every live entry. A caller holding a pointer or slice across a
//! possible new-key `put` must re-fetch it.

const std = @import("std");

/// Upper bound on live cache entries (focus-property cache in focus.zig,
/// border/hints/title cache in title_cache.zig). Beyond the ceiling windows
/// still work, they fall through to the live X11 path. Lives here because both
/// caches are `IdMap` instantiations.
pub const max_window_cache: usize = 512;

pub fn IdMap(comptime V: type, comptime capacity: usize) type {
    comptime {
        if (capacity == 0) @compileError("IdMap capacity must be > 0");
    }
    return struct {
        const Self = @This();

        /// Slot count is a power of two > capacity so the load factor stays
        /// below 1 and probing always finds an empty slot.
        const slots = std.math.ceilPowerOfTwo(usize, capacity + 1) catch unreachable;
        const slot_mask = slots - 1;

        /// Window IDs are never 0, so it is the "never used" sentinel.
        const empty: u32 = 0;
        /// Marks a deleted slot that probing must step over. Both sentinels
        /// lie outside the 29-bit XID space.
        const tomb: u32 = std.math.maxInt(u32);

        keys: [slots]u32 = @splat(empty),
        vals: [slots]V = undefined,
        len: usize = 0,
        tombstones: usize = 0,

        fn home(id: u32) usize {
            // Fibonacci hashing spreads sequential XIDs across the table.
            const h = @as(u64, id) *% 0x9E3779B97F4A7C15;
            return @as(usize, @intCast(h >> 32)) & slot_mask;
        }

        /// Slot holding `id`, or null when absent. Stops at the first empty
        /// slot (tombstones are stepped over). Bounded by `slots` probes so it
        /// total-returns even if the always-one-empty-slot invariant is lost.
        fn find(self: *const Self, id: u32) ?usize {
            std.debug.assert(id != empty and id != tomb);
            var i = home(id);
            var probes: usize = 0;
            while (probes < slots) : (probes += 1) {
                const k = self.keys[i];
                if (k == empty) return null;
                if (k == id) return i;
                i = (i + 1) & slot_mask;
            }
            return null;
        }

        pub fn get(self: *const Self, id: u32) ?V {
            const i = self.find(id) orelse return null;
            return self.vals[i];
        }

        /// Pointer form of `get`: a pointer to `id`'s stored value, or null.
        /// Writers update in place through it and readers borrow slices out of
        /// it (the title-cache contract), so a lookup never copies the value.
        pub fn getPtr(self: *Self, id: u32) ?*V {
            const i = self.find(id) orelse return null;
            return &self.vals[i];
        }

        /// Test seam: `true` when `id` has a live entry.
        pub fn contains(self: *const Self, id: u32) bool {
            return self.find(id) != null;
        }

        /// Inserts or overwrites. Returns false (table untouched) when
        /// `capacity` live entries are already held.
        ///
        /// Overwriting an existing key keeps its slot. Inserting a new key may
        /// trigger `rehash`, which relocates every live entry (see the
        /// pointer-stability note at the top of the file).
        pub fn put(self: *Self, id: u32, value: V) bool {
            std.debug.assert(id != empty and id != tomb);
            // One probe pass handles both overwrite and insertion: remember
            // the first tombstone on the probe chain so an absent key can
            // reuse it instead of scanning the chain a second time.
            var i = home(id);
            var first_tomb: ?usize = null;
            var probes: usize = 0;
            while (probes < slots) : (probes += 1) {
                const k = self.keys[i];
                if (k == id) {
                    self.vals[i] = value;
                    return true;
                }
                if (k == empty) {
                    if (self.len == capacity) return false;
                    const slot = first_tomb orelse i;
                    if (first_tomb != null) self.tombstones -= 1;
                    self.len += 1;
                    self.keys[slot] = id;
                    self.vals[slot] = value;
                    // The insert may have consumed the last empty slot while a
                    // tombstone survived: then every slot is live-or-tomb and
                    // the next find/put spins forever. Rehash to drop
                    // tombstones.
                    if (self.len + self.tombstones == slots) self.rehash();
                    return true;
                }
                if (k == tomb and first_tomb == null) first_tomb = i;
                i = (i + 1) & slot_mask;
            }
            // Defensive: the always-one-empty-slot invariant guarantees the
            // probe hits an open slot, so this is unreachable in a kept-
            // invariant table. Report full rather than spin.
            return false;
        }

        pub fn remove(self: *Self, id: u32) bool {
            const i = self.find(id) orelse return false;
            self.keys[i] = tomb;
            self.vals[i] = undefined;
            self.len -= 1;
            self.tombstones += 1;
            return true;
        }

        /// Test seam: number of live entries.
        pub fn count(self: *const Self) usize {
            return self.len;
        }

        /// Same shape as Store.Item, so one loop shape covers both maps.
        pub const Item = struct { key: u32, val: *const V };

        /// Forward iterator over live entries, mirroring Store.Iterator so
        /// callers can range an IdMap and a Store with the same shape.
        ///
        /// Walks the SLOT ARRAY and skips empty and tombstone slots, bounded by
        /// a live-count countdown. It cannot scan `keys[0..len]`: `put` places
        /// each entry at a Fibonacci-hashed slot with linear probing, so live
        /// entries are scattered and a dense prefix scan would return whatever
        /// unoccupied slots it hit (reading the `empty` sentinel as a live key
        /// of 0).
        pub const Iterator = struct {
            map: *const Self,
            pos: usize = 0,
            remaining: usize,

            pub fn next(self: *Iterator) ?Item {
                // `pos` advances on EVERY step, not on the continue
                // expression: a `while (...) : (self.pos += 1)` form skips the
                // increment on the `return` path, so the iterator would return
                // the same slot forever while only the countdown moved.
                while (self.pos < slots and self.remaining > 0) {
                    const i = self.pos;
                    self.pos += 1;
                    const k = self.map.keys[i];
                    if (k == empty or k == tomb) continue;
                    self.remaining -= 1;
                    return .{ .key = k, .val = &self.map.vals[i] };
                }
                return null;
            }
        };
        pub fn iterator(self: *const Self) Iterator {
            return .{ .map = self, .remaining = self.len };
        }

        pub fn clear(self: *Self) void {
            self.keys = @splat(empty);
            self.vals = undefined;
            self.len = 0;
            self.tombstones = 0;
        }

        /// Drops tombstones in place by re-inserting the live entries.
        /// Relocates every live entry, invalidating outstanding pointers.
        fn rehash(self: *Self) void {
            const old_keys = self.keys;
            const old_vals = self.vals;
            self.keys = @splat(empty);
            self.len = 0;
            self.tombstones = 0;
            for (old_keys, old_vals) |k, v| {
                if (k == empty or k == tomb) continue;
                var i = home(k);
                // len <= capacity < slots, so a fresh table always has an empty
                // slot for every live entry.
                while (self.keys[i] != empty) i = (i + 1) & slot_mask;
                self.keys[i] = k;
                self.vals[i] = v;
                self.len += 1;
            }
        }
    };
}
