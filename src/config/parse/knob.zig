//! Knob vocabulary and the reflection engine applying fragment knob tables.

const std = @import("std");
const log = std.log.scoped(.knob);
const parser = @import("parser");
const types = @import("types");
const scaling = @import("scaling");
const color = @import("color");

pub const Placement = struct {
    section: []const u8,
    key: []const u8,
};

pub fn place(section: []const u8, key: []const u8) Placement {
    return .{ .section = section, .key = key };
}

pub fn knob(places: []const Placement, target: []const u8, kind: Kind) Knob {
    return .{ .places = places, .target = target, .kind = kind };
}

pub fn knobGated(places: []const Placement, target: []const u8, kind: Kind, requires: []const u8) Knob {
    return .{ .places = places, .target = target, .kind = kind, .requires = requires };
}

pub const EnumRead = struct {
    T: type,
    ci: bool = false,
    warn: bool = false,
    default_label: []const u8 = "",
};

pub const Kind = union(enum) {
    b,
    int: struct { T: type, min: ?comptime_int = null, max: ?comptime_int = null },
    scalable: f32,
    scalable_free,
    auto_scalable,
    color,
    color_from: []const u8,
    color_opt: []const u8,
    ratio,
    ratio_strict,
    str,
    opt_float: struct { min: f32, max: f32 },
    enum_read: EnumRead,
};

pub const Knob = struct {
    places: []const Placement,
    target: []const u8,
    kind: Kind,
    requires: []const u8 = "",
    copy_when_absent: bool = false,
    needs: []const []const u8 = &.{},
};

fn fieldTypeAt(comptime root: type, comptime path: []const u8) ?type {
    comptime {
        var cur = root;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |seg| {
            const idx = std.meta.fieldIndex(cur, seg) orelse return null;
            const t = @typeInfo(cur).@"struct".field_types[idx];
            // Last segment is the answer even when its type is a struct (ScalableValue is one).
            if (it.peek() == null) return t;
            if (@typeInfo(t) != .@"struct" or t == f64) return null;
            cur = t;
        }
        return null;
    }
}

pub fn FieldType(comptime T: type, comptime path: []const u8) type {
    comptime {
        @setEvalBranchQuota(50_000);
        return fieldTypeAt(T, path) orelse @compileError(
            "knob: '" ++ path ++ "' does not name a field of " ++ @typeName(T),
        );
    }
}

inline fn walkPtr(comptime T: type, base: *T, comptime path: []const u8) *FieldType(T, path) {
    const dot = comptime std.mem.indexOfScalar(u8, path, '.');
    if (dot) |d| {
        const head = path[0..d];
        const H = @TypeOf(@field(@as(T, undefined), head));
        return walkPtr(H, &@field(base, head), path[d + 1 ..]);
    }
    return &@field(base, path);
}

inline fn walkVal(comptime T: type, base: *const T, comptime path: []const u8) FieldType(T, path) {
    const dot = comptime std.mem.indexOfScalar(u8, path, '.');
    if (dot) |d| {
        const head = path[0..d];
        const H = @TypeOf(@field(@as(T, undefined), head));
        return walkVal(H, &@field(base, head), path[d + 1 ..]);
    }
    return @field(base, path);
}

pub fn value(comptime CfgT: type, cfg: *const CfgT, comptime path: []const u8) FieldType(CfgT, path) {
    return walkVal(CfgT, cfg, path);
}

fn isScalarLeaf(comptime t: type) bool {
    if (t == types.ScalableValue or t == types.Color) return true;
    return switch (@typeInfo(t)) {
        .optional => |o| o.child == []const u8,
        .pointer => |p| p.size == .slice and p.child == u8,
        .@"enum", .bool, .int, .float, .comptime_int, .comptime_float => true,
        else => false,
    };
}

/// Comptime contract: targets exist, scalar leaves are covered or bespoke,
/// bespoke names exist, and `needs` precede their consumers.
pub fn validateTable(
    comptime CfgT: type,
    comptime knobs: []const Knob,
    comptime bespoke: []const []const u8,
) void {
    comptime {
        @setEvalBranchQuota(400_000);
        for (knobs) |k| {
            if (fieldTypeAt(CfgT, k.target) == null) @compileError(
                "knob table: target '" ++ k.target ++ "' does not name a field of " ++ @typeName(CfgT),
            );
        }
        // Plain comptime string accumulation: calling append on a local ArrayList
        // in container-scope comptime resolves to the unbound method.
        var unclaimed: []const u8 = "";
        var unclaimed_n: usize = 0;
        const cfg_info = @typeInfo(CfgT).@"struct";
        for (cfg_info.field_names, cfg_info.field_types) |path, T| {
            if (!isScalarLeaf(T)) continue;
            var covered = false;
            for (knobs) |k| {
                if (std.mem.eql(u8, k.target, path)) covered = true;
            }
            for (bespoke) |b| {
                if (std.mem.eql(u8, b, path)) covered = true;
            }
            if (!covered) {
                unclaimed = unclaimed ++ path ++ ", ";
                unclaimed_n += 1;
            }
        }
        if (unclaimed_n != 0) @compileError(
            "knob table for " ++ @typeName(CfgT) ++ ": " ++
                std.fmt.comptimePrint("{d}", .{unclaimed_n}) ++
                " config fields are neither a knob target nor listed bespoke, " ++
                "so no code path would ever write them (they would be dead): " ++ unclaimed,
        );
        for (bespoke) |b| {
            if (fieldTypeAt(CfgT, b) == null) @compileError(
                "knob table bespoke entry: '" ++ b ++ "' does not name a field of " ++ @typeName(CfgT),
            );
        }
        for (knobs, 0..) |k, i| {
            for (k.needs) |needed| {
                var found: bool = false;
                for (knobs, 0..) |producer, j| {
                    if (j < i and std.mem.eql(u8, producer.target, needed)) found = true;
                }
                if (!found) @compileError(
                    "knob table: knob '" ++ k.target ++ "' reads '" ++ needed ++
                        "', which no EARLIER knob supplies; move that knob above it " ++
                        "(or fix the sibling name)",
                );
            }
        }
    }
}

fn reject(
    comptime T: type,
    key: []const u8,
    value_: T,
    comptime verb: []const u8,
    bound: T,
    default: anytype,
) @TypeOf(default) {
    log.warn(
        "Value for '{s}' ({any}) " ++ verb ++ " ({any}), using default",
        .{ key, value_, bound },
    );
    return default;
}

fn getInRange(
    comptime T: type,
    section: *parser.Section,
    key: []const u8,
    default: T,
    comptime min: ?comptime_int,
    comptime max: ?comptime_int,
) T {
    comptime {
        switch (@typeInfo(T)) {
            .int => |i| if (i.bits > 64) @compileError(
                "int knob wider than 64 bits: " ++ @typeName(T),
            ),
            else => @compileError("Unsupported type: " ++ @typeName(T)),
        }
    }
    const i = section.getAsOrWarn(i64, key) orelse return default;
    // Check the type's span before casting so @intCast cannot trap.
    const lo: i64 = std.math.minInt(T);
    const hi: i64 = @min(std.math.maxInt(T), std.math.maxInt(i64));
    if (i < lo) return reject(i64, key, i, "below minimum", lo, default);
    if (i > hi) return reject(i64, key, i, "above maximum", hi, default);
    const val: T = @intCast(i);
    if (comptime min) |m| if (val < m) return reject(T, key, val, "below minimum", m, default);
    if (comptime max) |m| if (val > m) return reject(T, key, val, "above maximum", m, default);
    return val;
}

fn getScalableInRange(
    section: *parser.Section,
    key: []const u8,
    default: ?types.ScalableValue,
    min: f32,
    comptime fallback_label: []const u8,
) ?types.ScalableValue {
    const val = section.getAsOrWarn(types.ScalableValue, key) orelse return default;
    if (val.value < min) {
        log.warn(
            "Value for '{s}' ({d}) below minimum ({d}), using {s}",
            .{ key, val.value, min, fallback_label },
        );
        return default;
    }
    return val;
}

fn getRatio(comptime ints_are_percent: bool, section: *parser.Section, key: []const u8, default: f32) f32 {
    const val = section.get(key) orelse return default;
    if (val.asScalar(i64)) |i| {
        if (comptime ints_are_percent) {
            if (i < 0 or i > 100) {
                log.warn("Invalid {s} value {} (must be 0-100), using default", .{ key, i });
                return default;
            }
            if (i == 1) {
                log.warn("{s} value 1 is ambiguous (1% or 1.0 ratio?); " ++
                    "treating as 1%. Use '1.0' or '100%' for 100%.", .{key});
                return 0.01;
            }
            return @as(f32, @floatFromInt(i)) / 100.0;
        }
        log.warn(
            "{s} value {d} is a bare integer; write a ratio (0.0-1.0) or a percentage (0-100%), using default",
            .{ key, i },
        );
        return default;
    }
    if (val.asScalar(types.ScalableValue)) |s| {
        const f = scaling.asRatio(s);
        if (f < 0.0 or f > 1.0) {
            log.warn(
                "Invalid {s} value {d} (must be 0.0-1.0 or 0-100%), using default",
                .{ key, f },
            );
            return default;
        }
        return f;
    }
    if (val.asScalar([]const u8)) |str|
        log.warn(
            "{s} value '{s}' is quoted; write it unquoted (e.g. {s} = 0.5), using default",
            .{ key, str, key },
        )
    else if (val != .array)
        log.warn(
            "{s} expects a number or ratio, got an unreadable value; using default",
            .{key},
        );
    return default;
}

pub fn assignStr(allocator: std.mem.Allocator, view: *?[]const u8, val: []const u8) !void {
    const copy = try allocator.dupe(u8, val);
    if (view.*) |old| allocator.free(old);
    view.* = copy;
}

pub fn applyAll(
    comptime CfgT: type,
    doc: *parser.Document,
    allocator: std.mem.Allocator,
    cfg: *CfgT,
    comptime knobs: []const Knob,
) !void {
    const palette: *const std.StringHashMap(types.Color) = &doc.palette;
    inline for (knobs) |k| knob: {
        if (comptime k.requires.len > 0) {
            if (doc.getSection(k.requires) == null) break :knob;
        }
        const hit: ?struct { sec: *parser.Section, key: []const u8 } = blk: {
            for (k.places) |pl| {
                if (doc.getSection(pl.section)) |sec| break :blk .{ .sec = sec, .key = pl.key };
            }
            break :blk null;
        };
        const p = walkPtr(CfgT, cfg, k.target);
        switch (k.kind) {
            .b => if (hit) |h| {
                if (h.sec.getAsOrWarn(bool, h.key)) |v| p.* = v;
            },
            .int => |spec| if (hit) |h| {
                p.* = getInRange(spec.T, h.sec, h.key, p.*, spec.min, spec.max);
            },
            .scalable => |min| if (hit) |h| {
                if (getScalableInRange(h.sec, h.key, p.*, min, "default")) |v| p.* = v;
            },
            .scalable_free => if (hit) |h| {
                if (h.sec.getAsOrWarn(types.ScalableValue, h.key)) |v| p.* = v;
            },
            .auto_scalable => if (hit) |h| {
                p.* = getScalableInRange(h.sec, h.key, null, 0, "auto");
            },
            .color => if (hit) |h| {
                if (h.sec.get(h.key)) |val|
                    p.* = color.getColorFromValue(h.key, val, p.*, palette);
            },
            .color_from => |sibling| {
                const fallback = walkVal(CfgT, cfg, sibling);
                if (hit) |h| {
                    p.* = if (h.sec.get(h.key)) |val|
                        color.getColorFromValue(h.key, val, fallback, palette)
                    else
                        fallback;
                } else if (comptime k.copy_when_absent) {
                    p.* = fallback;
                }
            },
            .color_opt => |sibling| if (hit) |h| {
                if (h.sec.get(h.key)) |val|
                    p.* = color.getColorFromValue(h.key, val, walkVal(CfgT, cfg, sibling), palette);
            },
            .ratio => if (hit) |h| {
                p.* = getRatio(true, h.sec, h.key, p.*);
            },
            .ratio_strict => if (hit) |h| {
                p.* = getRatio(false, h.sec, h.key, p.*);
            },
            .str => if (hit) |h| {
                if (h.sec.getAsOrWarn([]const u8, h.key)) |val| try assignStr(allocator, p, val);
            },
            .opt_float => |spec| if (hit) |h| {
                if (h.sec.getAsOrWarn(f32, h.key)) |v| {
                    if (v < spec.min or v > spec.max) {
                        log.warn(
                            "{s}.{s} = {d} is outside {d}..{d}; ignoring and detecting instead",
                            .{ h.sec.name, h.key, v, spec.min, spec.max },
                        );
                    } else p.* = v;
                }
            },
            .enum_read => |er| if (hit) |h| {
                if (h.sec.getAsOrWarn([]const u8, h.key)) |s| {
                    const parsed = if (er.ci)
                        types.enumFromString(er.T, s)
                    else
                        std.meta.stringToEnum(er.T, s);
                    if (parsed) |v| {
                        p.* = v;
                    } else if (er.warn) {
                        log.warn(
                            "Unknown {s} '{s}', using default '{s}'",
                            .{ h.key, s, er.default_label },
                        );
                    }
                }
            },
        }
    }
}

pub const SchemaEntry = struct {
    places: []const []const u8,
    target: []const u8,
    type_label: []const u8,
    default: []const u8,
    range: []const u8,
    values: []const []const u8,
    requires: []const u8,
};

pub const SchemaTable = struct {
    root: type,
    knobs: []const Knob,
};

pub fn collectSchema(comptime tables: []const SchemaTable) []const SchemaEntry {
    comptime {
        @setEvalBranchQuota(400_000);
        var out: []const SchemaEntry = &.{};
        for (tables) |t| {
            for (t.knobs) |k| {
                out = out ++ &[_]SchemaEntry{schemaEntry(t.root, k)};
            }
        }
        return out;
    }
}

pub fn schemaJson(comptime entries: []const SchemaEntry) []const u8 {
    comptime {
        @setEvalBranchQuota(400_000);
        var s: []const u8 = "[\n";
        for (entries, 0..) |e, i| {
            s = s ++ "  {\"places\":[";
            for (e.places, 0..) |p, pi| {
                if (pi != 0) s = s ++ ",";
                s = s ++ jsonString(p);
            }
            s = s ++ "],\"target\":" ++ jsonString(e.target) ++
                ",\"type\":" ++ jsonString(e.type_label) ++
                ",\"default\":" ++ e.default ++
                ",\"range\":" ++ jsonString(e.range) ++
                ",\"values\":[";
            for (e.values, 0..) |v, vi| {
                if (vi != 0) s = s ++ ",";
                s = s ++ jsonString(v);
            }
            s = s ++ "],\"requires\":" ++ jsonString(e.requires) ++ "}";
            if (i + 1 != entries.len) s = s ++ ",";
            s = s ++ "\n";
        }
        return s ++ "]";
    }
}

fn schemaEntry(comptime root: type, comptime k: Knob) SchemaEntry {
    comptime {
        var places: []const []const u8 = &.{};
        for (k.places) |p| {
            places = places ++ &[_][]const u8{
                if (p.section.len == 0) p.key else p.section ++ "." ++ p.key,
            };
        }
        var proto: root = .{};
        const v = value(root, &proto, k.target);
        return .{
            .places = places,
            .target = k.target,
            .type_label = typeLabel(k.kind),
            .default = fmtDefault(k.kind, @TypeOf(v), v),
            .range = rangeOf(k.kind),
            .values = valueLabels(k.kind),
            .requires = k.requires,
        };
    }
}

fn typeLabel(comptime kind: Kind) []const u8 {
    return switch (kind) {
        .b => "bool",
        .int => "int",
        .str => "string",
        .opt_float => "float",
        .scalable, .scalable_free, .auto_scalable => "scalable",
        .color, .color_from, .color_opt => "color",
        .ratio, .ratio_strict => "ratio",
        .enum_read => "enum",
    };
}

fn rangeOf(comptime kind: Kind) []const u8 {
    return switch (kind) {
        .int => |i| blk: {
            if (i.min == null and i.max == null) break :blk "";
            const lo = if (i.min) |m| std.fmt.comptimePrint("{d}", .{m}) else "";
            const hi = if (i.max) |m| std.fmt.comptimePrint("{d}", .{m}) else "";
            break :blk lo ++ ".." ++ hi;
        },
        .opt_float => |f| std.fmt.comptimePrint("{d}..{d}", .{ f.min, f.max }),
        .ratio, .ratio_strict => "0..1",
        else => "",
    };
}

fn valueLabels(comptime kind: Kind) []const []const u8 {
    return switch (kind) {
        .enum_read => |er| comptime blk: {
            var out: []const []const u8 = &.{};
            for (@typeInfo(er.T).@"enum".field_names) |name| out = out ++ &[_][]const u8{name};
            break :blk out;
        },
        else => &.{},
    };
}

fn fmtDefault(comptime kind: Kind, comptime T: type, comptime v: T) []const u8 {
    comptime {
        const is_color = switch (kind) {
            .color, .color_from, .color_opt => true,
            else => false,
        };
        return switch (@typeInfo(T)) {
            .bool => if (v) "true" else "false",
            .int => if (is_color)
                std.fmt.comptimePrint("\"0x{x:0>6}\"", .{v})
            else
                std.fmt.comptimePrint("{d}", .{v}),
            .float => std.fmt.comptimePrint("{d}", .{v}),
            .optional => if (v) |inner| fmtDefault(kind, @TypeOf(inner), inner) else "null",
            .@"enum" => jsonString(@tagName(v)),
            .pointer => jsonString(v),
            .@"struct" => if (T == types.ScalableValue)
                jsonString(if (v.is_percentage)
                    std.fmt.comptimePrint("{d}%", .{v.value})
                else
                    std.fmt.comptimePrint("{d}", .{v.value}))
            else if (T == types.Color)
                jsonString(std.fmt.comptimePrint("0x{x:0>8}", .{v.raw()}))
            else
                @compileError("knob schema: unsupported default type " ++ @typeName(T)),
            else => @compileError("knob schema: unsupported default type " ++ @typeName(T)),
        };
    }
}

fn jsonString(comptime s: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "\"";
        for (s) |c| {
            const piece: []const u8 = switch (c) {
                '"' => "\\\"",
                '\\' => "\\\\",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                else => if (c < 0x20) std.fmt.comptimePrint("\\u{x:0>4}", .{c}) else &[_]u8{c},
            };
            out = out ++ piece;
        }
        return out ++ "\"";
    }
}
