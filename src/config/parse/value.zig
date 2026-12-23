//! Config-layer conversions from parsed document values to concrete field
//! types. Keeping these here leaves `parser.zig` as a pure document model and
//! lexer instead of teaching it config-specific aggregate types.

const std = @import("std");
const log = std.log.scoped(.parser);
const parser = @import("parser");
const types = @import("types");

const Value = parser.Value;

fn lastScalar(val: Value) ?Value {
    return switch (val) {
        .array => |arr| if (arr.accumulated and arr.list.items.len > 0) lastScalar(arr.list.items[arr.list.items.len - 1]) else null,
        else => val,
    };
}

/// Converts a scalar (or the last element of a duplicate-accumulated array)
/// to a config field type. Supported targets: i64, bool, f32, []const u8,
/// types.Color, and types.ScalableValue.
pub fn asScalar(val: Value, comptime T: type) ?T {
    const scalar = lastScalar(val) orelse return null;
    return switch (T) {
        i64 => if (scalar == .integer) scalar.integer else null,
        bool => if (scalar == .boolean) scalar.boolean else null,
        f32 => switch (scalar) {
            .integer => |i| @floatFromInt(i),
            .scalable => |sc| sc.value,
            else => null,
        },
        []const u8 => if (scalar == .string) scalar.string else null,
        types.Color => if (scalar == .color) scalar.color else null,
        types.ScalableValue => switch (scalar) {
            .scalable => |s| s,
            .integer => |i| types.ScalableValue.absolute(@floatFromInt(i)),
            else => null,
        },
        else => @compileError("asScalar: unsupported type " ++ @typeName(T)),
    };
}

pub fn asArray(val: Value) ?[]const Value {
    return val.asArray();
}

/// Reads `key`, marks it consumed, and converts it to `T` (`[]const Value`
/// returns the raw array). Returns null when absent or mistyped without
/// logging; use `getAsOrWarn` for typed diagnostics.
pub fn getAs(section: *parser.Section, comptime T: type, key: []const u8) ?T {
    const entry = section.getEntry(key) orelse return null;
    return if (T == []const Value) asArray(entry.value) else asScalar(entry.value, T);
}

/// Reads `key` once, marks it consumed, and warns with the entry's file:line
/// when the value is present but has the wrong type.
pub fn getAsOrWarn(section: *parser.Section, comptime T: type, key: []const u8) ?T {
    const entry = section.getEntry(key) orelse return null;
    const out = if (T == []const Value) asArray(entry.value) else asScalar(entry.value, T);
    if (out == null) {
        log.warn("Key '{s}' in section [{s}] expects {s}, got {s} ({s}:{d}); ignoring (keeping default)", .{
            key,
            section.name,
            typeLabel(T),
            valueTypeLabel(entry.value),
            parser.Section.fileLabel(entry.*),
            entry.line,
        });
    }
    return out;
}

fn typeLabel(comptime T: type) []const u8 {
    return switch (T) {
        i64, f32 => "a number",
        bool => "a boolean",
        []const u8 => "a string",
        []const Value => "an array",
        types.ScalableValue => "a size or percentage",
        types.Color => "a color",
        else => "a different type",
    };
}

fn valueTypeLabel(val: Value) []const u8 {
    return switch (val) {
        .integer => "a number",
        .boolean => "a boolean",
        .string => "a string",
        .array => "an array",
        .color => "a color",
        .scalable => "a size or percentage",
    };
}
