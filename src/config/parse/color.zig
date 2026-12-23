//! Config color semantics: typed value decoding, palette references, and `+`
//! color mixes. Raw hex literal decoding is `parser.parseColor` (lexing-level
//! token helper); this module owns config-level forms and resolution.

const std = @import("std");
const log = std.log.scoped(.color);
const parser = @import("parser");
const parse_value = @import("value");
const types = @import("types");

const Value = parser.Value;

pub fn colorFromValue(val: Value) ?types.Color {
    if (parse_value.asScalar(val, types.Color)) |c| return c;
    if (parse_value.asScalar(val, i64)) |i| {
        if (i < 0) return null;
        // Bare all-digit colors are hex: 6 digits = RRGGBB, 8 = RRGGBBAA.
        var buf: [20]u8 = undefined;
        const digits = std.fmt.bufPrint(&buf, "{d}", .{@as(u64, @intCast(i))}) catch return null;
        if (digits.len == 6 or digits.len == 8) return parser.parseColor(digits) catch null;
        return null;
    }
    if (parse_value.asScalar(val, []const u8)) |s| return parser.parseColor(s) catch null;
    return null;
}

const max_mix_operands = 8;
const mix_percent_total: u32 = 100;

const MixOperand = struct { color: types.Color, weight: ?u32 = null };

fn resolveMixOperand(operand: []const u8, palette: *const std.StringHashMap(types.Color)) ?types.Color {
    if (parser.parseColor(operand)) |c| return c else |_| {}
    return palette.get(operand);
}

fn resolveMixOperandValue(val: Value, palette: *const std.StringHashMap(types.Color)) ?types.Color {
    if (colorFromValue(val)) |c| return c;
    if (parse_value.asScalar(val, []const u8)) |s| return palette.get(s);
    return null;
}

fn pushMixOperand(out: *[max_mix_operands]MixOperand, count: *usize, color: types.Color, weight: ?u32) bool {
    if (count.* == max_mix_operands) return false;
    out[count.*] = .{ .color = color, .weight = weight };
    count.* += 1;
    return true;
}

fn extractMixOperands(val: Value, palette: *const std.StringHashMap(types.Color), out: *[max_mix_operands]MixOperand) ?usize {
    var count: usize = 0;

    // Match on the variant: scalar conversion descends into an array's last element.
    switch (val) {
        .string => |s| {
            if (std.mem.indexOfScalar(u8, s, '+') == null) return null;
            var it = std.mem.splitScalar(u8, s, '+');
            while (it.next()) |part| {
                const tagged = parser.splitWeightPrefix(part);
                const color = resolveMixOperand(tagged.operand, palette) orelse return null;
                if (!pushMixOperand(out, &count, color, tagged.weight)) return null;
            }
            return count;
        },
        .array => |arr| {
            // Only a literal array is a mix; accumulated duplicates use last-scalar descent.
            if (arr.accumulated) return null;
            const items = arr.list.items;
            if (items.len < 2) return null;
            var has_marker = false;
            for (items) |elem| {
                if (elem == .string) {
                    const s = elem.string;
                    if (std.mem.eql(u8, s, "+") or parser.isWeightToken(s)) {
                        has_marker = true;
                        break;
                    }
                }
            }
            if (!has_marker) {
                for (items) |elem| {
                    const color = resolveMixOperandValue(elem, palette) orelse return null;
                    if (!pushMixOperand(out, &count, color, null)) return null;
                }
                return count;
            }
            if (items.len < 3) return null;
            var last_was_operand = false;
            var pending_weight: ?u32 = null;
            var expecting_operand_after_plus = false;
            for (items) |elem| {
                if (elem == .string) {
                    const s = elem.string;
                    if (std.mem.eql(u8, s, "+")) {
                        if (!last_was_operand) return null;
                        last_was_operand = false;
                        expecting_operand_after_plus = true;
                        pending_weight = null;
                        continue;
                    }
                    if (parser.isWeightToken(s)) {
                        if (std.mem.startsWith(u8, s, "+")) {
                            if (!last_was_operand) return null;
                            last_was_operand = false;
                            expecting_operand_after_plus = true;
                            pending_weight = parser.weightFromToken(s);
                            continue;
                        }
                        if (!expecting_operand_after_plus) return null;
                        pending_weight = parser.weightFromToken(s);
                        continue;
                    }
                }
                if (last_was_operand) return null;
                const color = resolveMixOperandValue(elem, palette) orelse return null;
                if (!pushMixOperand(out, &count, color, if (expecting_operand_after_plus) pending_weight else null)) return null;
                last_was_operand = true;
                expecting_operand_after_plus = false;
                pending_weight = null;
            }
            if (!last_was_operand) return null;
            return count;
        },
        else => return null,
    }
}

fn scanWeights(parts: []const MixOperand) struct { any_explicit: bool, sum: u64 } {
    var any_explicit = false;
    var explicit_sum: u64 = 0;
    for (parts) |p| if (p.weight) |w| {
        any_explicit = true;
        explicit_sum += w;
    };
    return .{ .any_explicit = any_explicit, .sum = explicit_sum };
}

fn mixColors(parts: []const MixOperand) types.Color {
    const n = parts.len;
    if (n == 1) return parts[0].color;

    const stats = scanWeights(parts[1..]);

    var acc_a: u64 = 0;
    var acc_r: u64 = 0;
    var acc_g: u64 = 0;
    var acc_b: u64 = 0;
    var wsum: u64 = 0;
    var explicit_alpha = false;
    for (parts, 0..) |p, i| {
        const w: u64 = if (!stats.any_explicit)
            1
        else if (i == 0)
            mix_percent_total - stats.sum
        else
            p.weight orelse 0;
        const argb = p.color.argb;
        acc_a += ((argb >> 24) & 0xFF) * w;
        acc_r += ((argb >> 16) & 0xFF) * w;
        acc_g += ((argb >> 8) & 0xFF) * w;
        acc_b += (argb & 0xFF) * w;
        explicit_alpha = explicit_alpha or p.color.explicit_alpha;
        wsum += w;
    }
    if (wsum == 0) return .{ .argb = 0 };
    // Round half up.
    const a = (acc_a + wsum / 2) / wsum;
    const r = (acc_r + wsum / 2) / wsum;
    const g = (acc_g + wsum / 2) / wsum;
    const b = (acc_b + wsum / 2) / wsum;
    return .{ .argb = (@as(u32, @intCast(a)) << 24) |
        (@as(u32, @intCast(r)) << 16) | (@as(u32, @intCast(g)) << 8) |
        @as(u32, @intCast(b)), .explicit_alpha = explicit_alpha };
}

pub fn resolveColorExpr(val: Value, palette: *const std.StringHashMap(types.Color)) ?types.Color {
    var operands: [max_mix_operands]MixOperand = undefined;
    const count = extractMixOperands(val, palette, &operands) orelse return null;
    const parts = operands[0..count];
    if (parts.len == 0) return null;
    if (parts[0].weight != null) return null;
    const stats = scanWeights(parts);
    if (stats.any_explicit and stats.sum > mix_percent_total) return null;
    return mixColors(parts);
}

fn resolvePaletteDecl(val: Value, palette: *const std.StringHashMap(types.Color)) ?types.Color {
    if (colorFromValue(val)) |c| return c;
    if (val == .array) {
        if (resolveColorExpr(val, palette)) |c| return c;
        if (parse_value.asScalar(val, []const u8)) |s| return palette.get(s);
        return null;
    }
    if (parse_value.asScalar(val, []const u8)) |s| {
        if (std.mem.indexOfScalar(u8, s, '+') != null) return resolveColorExpr(val, palette);
        return palette.get(s);
    }
    return null;
}

pub fn collectPalette(doc: *parser.Document) void {
    var last: [parser.palette_var_names.len]?Value = undefined;
    for (parser.palette_var_names, 0..) |name, i| {
        var best: ?Value = null;
        var best_name: []const u8 = "";
        var iter = doc.sections.iterator();
        while (iter.next()) |entry| {
            const val = entry.value_ptr.get(name) orelse continue;
            if (std.mem.lessThan(u8, best_name, entry.key_ptr.*)) {
                best_name = entry.key_ptr.*;
                best = val;
            }
        }
        if (doc.root.get(name)) |val| best = val;
        last[i] = best;
    }

    var progress = true;
    var rounds: usize = 0;
    while (progress and rounds <= parser.palette_var_names.len) {
        progress = false;
        rounds += 1;
        for (last, 0..) |may, i| {
            if (may == null) continue;
            const name = parser.palette_var_names[i];
            if (resolvePaletteDecl(may.?, &doc.palette)) |c| {
                // Palette population is best-effort: on OOM the variable is
                // dropped and referencing colors fall back to their defaults.
                doc.palette.put(name, c) catch {};
                last[i] = null;
                progress = true;
            }
        }
    }

    for (last, 0..) |may, i| {
        if (may != null) {
            log.warn("Palette variable '{s}' is a cyclic or unresolvable color expression; ignoring (referencing colors fall back to defaults)", .{parser.palette_var_names[i]});
        }
    }
}

fn isMixAttempt(val: parser.Value) bool {
    if (val != .array) return false;
    for (val.asArray().?) |item| {
        if (parse_value.asScalar(item, []const u8)) |s| {
            if (std.mem.indexOfScalar(u8, s, '+') != null) return true;
        }
        if (parser.isWeightToken(parse_value.asScalar(item, []const u8) orelse "")) return true;
    }
    return false;
}

pub fn getColorFromValue(key: []const u8, val: parser.Value, default: types.Color, palette: *const std.StringHashMap(types.Color)) types.Color {
    if (colorFromValue(val)) |c| return c;
    if (resolveColorExpr(val, palette)) |c| return c;
    if (isMixAttempt(val)) {
        log.warn("Invalid color mix for '{s}': coalesced + weights may not exceed 100 and the head operand cannot carry a weight (using default)", .{key});
        return default;
    }
    if (parse_value.asScalar(val, []const u8)) |s| {
        if (palette.get(s)) |c| return c;
        log.warn("Invalid color for {s}: '{s}' (not a hex code, palette reference, or + mix)", .{ key, s });
        return default;
    }
    log.warn("Value for '{s}' is not a color (expected '#RRGGBB', '#RRGGBBAA', '0xRRGGBB', '0xRRGGBBAA', a bare 6/8-digit hex number, a palette reference, or a + mix), using default", .{key});
    return default;
}
