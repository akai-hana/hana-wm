//! X-free keymap utilities: given an `xkb_keymap`, build a flat keycode→keysym table and reverse keysym lookup without X dependencies.

const std = @import("std");

pub const xkb = @import("c_xkb");

pub const x11_min_keycode: u8 = 8;
pub const x11_max_keycode: usize = 256;

pub const xkb_context = xkb.struct_xkb_context;
const xkb_keymap = xkb.struct_xkb_keymap;

pub const XKB_KEY_NoSymbol: u32 = xkb.XKB_KEY_NoSymbol;

pub const reverse_capacity = x11_max_keycode - x11_min_keycode;

const keymap_health_hi: u8 = 128;

const min_keymap_symbols: u32 = 40;

fn baseSymbol(km: *xkb_keymap, kc: u8) u32 {
    var syms: [*c]const u32 = undefined;
    const n = xkb.xkb_keymap_key_get_syms_by_level(km, @intCast(kc), 0, 0, &syms);
    if (n > 0) return syms[0];
    return XKB_KEY_NoSymbol;
}

const BuiltTable = struct { table: [x11_max_keycode]u32, healthy: bool };

pub fn buildKeysymTable(km: *xkb_keymap) BuiltTable {
    var table: [x11_max_keycode]u32 = @splat(XKB_KEY_NoSymbol);
    var valid_keys: u32 = 0;
    for (x11_min_keycode..x11_max_keycode) |kc| {
        const sym = baseSymbol(km, @intCast(kc));
        table[kc] = sym;
        if (sym != XKB_KEY_NoSymbol and kc < keymap_health_hi) valid_keys += 1;
    }
    return .{ .table = table, .healthy = valid_keys >= min_keymap_symbols };
}

const ReverseEntry = struct { keysym: u32, keycode: u8 };

pub const ReverseIndex = struct {
    index: [reverse_capacity]ReverseEntry,
    len: usize,

    pub fn find(self: *const ReverseIndex, keysym: u32) ?u8 {
        var lo: usize = 0;
        var hi: usize = self.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const e = self.index[mid];
            if (e.keysym == keysym) return e.keycode;
            if (e.keysym < keysym) lo = mid + 1 else hi = mid;
        }
        return null;
    }
};

pub fn buildReverseIndex(table: [x11_max_keycode]u32) ReverseIndex {
    var out: [reverse_capacity]ReverseEntry = undefined;
    var n: usize = 0;
    for (x11_min_keycode..x11_max_keycode) |kc| {
        const sym = table[kc];
        if (sym == XKB_KEY_NoSymbol) continue;
        // Insertion sort by keysym ascending, LOWEST keycode first on a tie --
        // stable on keycode order because the scan is in keycode order.
        var j = n;
        while (j > 0) {
            const prev = out[j - 1];
            if (prev.keysym < sym or (prev.keysym == sym and prev.keycode <= kc)) break;
            out[j] = prev;
            j -= 1;
        }
        out[j] = .{ .keysym = sym, .keycode = @intCast(kc) };
        n += 1;
    }
    // Compacting adjacent duplicates AFTER the sort is what makes the lowest-keycode
    // tie-break real. Compacting during the scan (comparing against the last
    // APPENDED entry) only catches duplicates adjacent in KEYCODE order, and keysyms
    // are not ordered by keycode: with kc10=X, kc11=Y, kc12=X the scan compares X
    // against Y, misses the tie and appends both -- then bisection can land on
    // either, so a binding on a keysym carried by two keys could grab the higher
    // keycode and silently stop responding to the lower one.
    var w: usize = 0;
    for (out[0..n]) |e| {
        if (w > 0 and out[w - 1].keysym == e.keysym) continue;
        out[w] = e;
        w += 1;
    }
    return .{ .index = out, .len = w };
}

pub fn keysymFromName(name: []const u8) u32 {
    // xkb_keysym_from_name wants a NUL-terminated C string; a name without an embedded
    // NUL would hand it an unterminated buffer and read out of bounds. Copy into our
    // own NUL-terminated buffer regardless.
    var buf: [256]u8 = undefined;
    const z = std.mem.sliceTo(name, 0);
    const n = @min(z.len, buf.len - 1);
    @memcpy(buf[0..n], z[0..n]);
    buf[n] = 0;
    return xkb.xkb_keysym_from_name(&buf, xkb.XKB_KEYSYM_CASE_INSENSITIVE);
}

pub fn keysymGetName(keysym: u32, buf: []u8) []const u8 {
    const n = xkb.xkb_keysym_get_name(keysym, buf.ptr, buf.len);
    const len: usize = if (n < 0) 0 else @min(@as(usize, @intCast(n)), buf.len);
    return buf[0..len];
}
