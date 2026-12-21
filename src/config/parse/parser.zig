//! Config document model and dialect reader for hana's TOML-like format.
const std = @import("std");
const log = std.log.scoped(.parser);
const types = @import("types");

pub const ParseError = error{
    InvalidSyntax,
    InvalidSection,
    InvalidValue,
    InvalidColor,
    OutOfMemory,
};

pub const Value = union(enum) {
    integer: i64,
    boolean: bool,
    string: []const u8,
    // `accumulated` marks duplicate-key arrays (later declaration wins for scalar reads);
    // literal arrays are never scalars and stay intact for array/color-mix consumers.
    array: struct { list: std.ArrayList(Value), accumulated: bool = false },
    color: types.Color,
    scalable: types.ScalableValue,

    fn lastScalar(self: Value) ?Value {
        return switch (self) {
            .array => |arr| if (arr.accumulated and arr.list.items.len > 0)
                arr.list.items[arr.list.items.len - 1].lastScalar()
            else
                null,
            else => self,
        };
    }

    pub fn asScalar(self: Value, comptime T: type) ?T {
        const scalar = self.lastScalar() orelse return null;
        return switch (T) {
            i64 => switch (scalar) {
                .integer => |i| i,
                else => null,
            },
            bool => switch (scalar) {
                .boolean => |b| b,
                else => null,
            },
            // Bare numbers arrive as integer or scalable; both widen to f32.
            f32 => switch (scalar) {
                .integer => |i| @floatFromInt(i),
                .scalable => |sc| sc.value,
                else => null,
            },
            []const u8 => switch (scalar) {
                .string => |s| s,
                else => null,
            },
            types.Color => switch (scalar) {
                .color => |c| c,
                else => null,
            },
            types.ScalableValue => switch (scalar) {
                .scalable => |s| s,
                .integer => |i| types.ScalableValue.absolute(@floatFromInt(i)),
                else => null,
            },
            else => @compileError("asScalar: unsupported type " ++ @typeName(T)),
        };
    }

    pub inline fn asArray(self: Value) ?[]const Value {
        return switch (self) {
            .array => |arr| arr.list.items,
            else => null,
        };
    }
};

pub const Section = struct {
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    name: []const u8 = "",
    // (section, key) pairs where duplicate accumulation is intentional, so scalar reads do not warn.
    accumulate_exempt: []const types.SectionKey = &.{},

    pub const Entry = struct {
        key: []const u8,
        value: Value,
        line: usize = 0,
        file: []const u8 = "",
        consumed: bool = false,
        duplicated: bool = false,
        scalar_dup_warned: bool = false,
    };

    fn indexOf(self: *const Section, key: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.key, key)) return i;
        }
        return null;
    }

    fn fileLabel(e: Entry) []const u8 {
        return if (e.file.len == 0) "<input>" else e.file;
    }

    pub fn orderedIterator(self: *Section) OrderedIterator {
        return .{ .section = self, .idx = 0 };
    }

    pub fn markConsumed(self: *Section, key: []const u8) void {
        const i = self.indexOf(key) orelse return;
        self.entries.items[i].consumed = true;
    }

    pub fn warnUnconsumed(self: *const Section, section_name: []const u8) void {
        for (self.entries.items) |e| {
            if (e.consumed) continue;
            log.warn(
                "Unrecognized key '{s}' in section [{s}] ({s}:{d}); ignoring",
                .{ e.key, section_name, fileLabel(e), e.line },
            );
        }
    }

    pub fn get(self: *Section, key: []const u8) ?Value {
        const i = self.indexOf(key) orelse return null;
        self.entries.items[i].consumed = true;
        self.warnScalarDuplicate(i);
        return self.entries.items[i].value;
    }

    fn warnScalarDuplicate(self: *Section, i: usize) void {
        const e = &self.entries.items[i];
        if (e.value != .array) return;
        if (!e.duplicated or e.scalar_dup_warned) return;
        var exempt = self.name.len == 0 and std.mem.eql(u8, e.key, "include");
        if (!exempt) {
            for (self.accumulate_exempt) |sk| {
                if (std.mem.eql(u8, sk.section, self.name) and
                    (sk.key.len == 0 or std.mem.eql(u8, sk.key, e.key)))
                {
                    exempt = true;
                    break;
                }
            }
        }
        if (exempt) return;
        e.scalar_dup_warned = true;
        log.warn(
            "Duplicate key '{s}' in section [{s}] accumulates into an array ({d} declarations, first at {s}:{d}); scalar reads use the last value",
            .{ e.key, if (self.name.len == 0) "root" else self.name, e.value.array.list.items.len, fileLabel(e.*), e.line },
        );
    }

    pub fn getAs(self: *Section, comptime T: type, key: []const u8) ?T {
        const v = self.get(key) orelse return null;
        return switch (T) {
            []const Value => v.asArray(),
            else => v.asScalar(T),
        };
    }

    pub fn getAsOrWarn(self: *Section, comptime T: type, key: []const u8) ?T {
        const out = self.getAs(T, key);
        if (out == null) {
            if (self.indexOf(key)) |i| {
                const e = self.entries.items[i];
                log.warn(
                    "Key '{s}' in section [{s}] expects {s}, got {s} ({s}:{d}); ignoring (keeping default)",
                    .{ key, self.name, typeLabel(T), valueTypeLabel(e.value), fileLabel(e), e.line },
                );
            }
        }
        return out;
    }
};

pub fn expectedForm(err: ParseError) []const u8 {
    return switch (err) {
        error.InvalidSyntax => "a bare key (letters, digits, '_', '-', '+', '/'; no dots — dotted names belong in section headers)",
        error.InvalidSection => "a section header of the form [name] (one level, no quotes needed)",
        error.InvalidValue => "a value: a number, true/false, a quoted string, a [list], " ++
            "a color (#RRGGBB / 0xRRGGBB), or a size (10 for px, 10% of base; no px suffix)",
        error.InvalidColor => "a color: #RRGGBB, #RRGGBBAA, 0xRRGGBB, 0xRRGGBBAA, or a 6/8-digit hex number",
        error.OutOfMemory => "enough memory to continue parsing",
    };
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

pub const OrderedIterator = struct {
    section: *Section,
    idx: usize,

    pub fn next(self: *OrderedIterator) ?struct { key: []const u8, value: Value } {
        if (self.idx >= self.section.entries.items.len) return null;
        const e = &self.section.entries.items[self.idx];
        self.idx += 1;
        e.consumed = true;
        return .{ .key = e.key, .value = e.value };
    }
};

pub const Document = struct {
    sections: std.StringHashMap(Section),
    root: Section,
    // Palette variables are collected after includes merge so later declaration wins.
    palette: std.StringHashMap(types.Color),
    had_errors: bool = false,
    suppress_lint: bool = false,

    pub fn init(allocator: std.mem.Allocator) Document {
        var sections = std.StringHashMap(Section).init(allocator);
        sections.ensureTotalCapacity(document_sections_reserve) catch |err|
            log.warn("Best-effort op failed (document section map reserve): {}", .{err});
        var palette = std.StringHashMap(types.Color).init(allocator);
        palette.ensureTotalCapacity(palette_var_names.len) catch |err|
            log.warn("Best-effort op failed (document palette reserve): {}", .{err});
        return .{ .sections = sections, .root = .{}, .palette = palette };
    }

    pub fn getSection(self: *Document, name: []const u8) ?*Section {
        return self.sections.getPtr(name);
    }

    pub fn installAccumulateExempt(self: *Document, exempt: []const types.SectionKey) void {
        self.root.accumulate_exempt = exempt;
        var it = self.sections.valueIterator();
        while (it.next()) |sec| sec.accumulate_exempt = exempt;
    }
};

pub const palette_var_names = [_][]const u8{
    types.palette_primary_color,
    types.palette_secondary_color,
    types.palette_alternative_color,
    types.palette_text_color,
};

const document_sections_reserve: usize = 8;

pub fn ensureArray(allocator: std.mem.Allocator, old_val: *Value) !void {
    if (old_val.* == .array) {
        old_val.array.accumulated = true;
        return;
    }
    var arr = try std.ArrayList(Value).initCapacity(allocator, 1);
    arr.appendAssumeCapacity(old_val.*);
    old_val.* = .{ .array = .{ .list = arr, .accumulated = true } };
}

pub fn accumulate(
    allocator: std.mem.Allocator,
    old_val: *Value,
    incoming: Value,
) !void {
    try ensureArray(allocator, old_val);
    if (incoming == .array) {
        try old_val.array.list.appendSlice(allocator, incoming.array.list.items);
    } else {
        try old_val.array.list.append(allocator, incoming);
    }
}

pub fn insertOrAccumulate(
    allocator: std.mem.Allocator,
    section: *Section,
    key: []const u8,
    value: Value,
    line: usize,
    file: []const u8,
) !void {
    if (section.indexOf(key)) |i| {
        const e = &section.entries.items[i];
        try accumulate(allocator, &e.value, value);
        e.duplicated = true;
    } else {
        try section.entries.append(allocator, .{ .key = key, .value = value, .line = line, .file = file });
    }
}

fn mergeSectionsInto(allocator: std.mem.Allocator, dst: *Section, src: *const Section) !void {
    // Raw entries, not orderedIterator: copying must not mark src keys consumed.
    for (src.entries.items) |e| {
        try insertOrAccumulate(allocator, dst, e.key, e.value, e.line, e.file);
    }
}

pub fn mergeDocumentsInto(
    allocator: std.mem.Allocator,
    dst: *Document,
    src: *const Document,
) !void {
    try mergeSectionsInto(allocator, &dst.root, &src.root);
    dst.had_errors = dst.had_errors or src.had_errors;

    var iter = src.sections.iterator();
    while (iter.next()) |entry| {
        const name = entry.key_ptr.*;
        if (dst.sections.getPtr(name)) |dst_sec| {
            try mergeSectionsInto(allocator, dst_sec, entry.value_ptr);
        } else {
            try dst.sections.put(name, entry.value_ptr.*);
        }
    }
}

fn parseWeightPrefix(s: []const u8) ?struct { weight: u32, end: usize } {
    const prefix = "(weight:";
    if (!std.mem.startsWith(u8, s, prefix)) return null;
    var i: usize = prefix.len;
    const digits_start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == digits_start) return null;
    const digits_end = i;
    if (i < s.len and s[i] == '%') i += 1;
    if (i >= s.len or s[i] != ')') return null;
    const weight = std.fmt.parseInt(u32, s[digits_start..digits_end], 10) catch return null;
    return .{ .weight = weight, .end = i + 1 };
}

pub fn isWeightToken(raw: []const u8) bool {
    return weightFromToken(raw) != null;
}

pub fn weightFromToken(raw: []const u8) ?u32 {
    const s = if (raw.len > 0 and raw[0] == '+') raw[1..] else raw;
    const p = parseWeightPrefix(s) orelse return null;
    if (p.end != s.len) return null;
    return p.weight;
}

pub fn splitWeightPrefix(part: []const u8) struct { weight: ?u32, operand: []const u8 } {
    const p = parseWeightPrefix(part) orelse return .{ .weight = null, .operand = part };
    return .{ .weight = p.weight, .operand = part[p.end..] };
}

fn hexPrefixLen(value: []const u8) ?usize {
    if (value.len == 0) return null;
    if (value[0] == '#') return 1;
    if (value.len > 2 and value[0] == '0' and (value[1] == 'x' or value[1] == 'X')) return 2;
    return null;
}

pub fn parseColor(value: []const u8) !types.Color {
    if (value.len == 0) return error.InvalidColor;

    const offset = hexPrefixLen(value) orelse 0;
    const hex_part = value[offset..];

    if (hex_part.len != 6 and hex_part.len != 8) return error.InvalidColor;

    const color = std.fmt.parseInt(u32, hex_part, 16) catch return error.InvalidColor;
    if (hex_part.len == 6) return .{ .argb = types.opaque_alpha | color };

    const alpha = (color & 0xFF) << 24;
    return .{ .argb = alpha | (color >> 8), .explicit_alpha = true };
}

const Parser = struct {
    allocator: std.mem.Allocator,
    content: []const u8,
    pos: usize,
    line: usize,
    line_start: usize = 0,
    had_errors: *bool,
    source_path: []const u8 = "",
    array_depth: usize = 0,

    fn init(allocator: std.mem.Allocator, content: []const u8, had_errors: *bool) Parser {
        return .{ .allocator = allocator, .content = content, .pos = 0, .line = 1, .had_errors = had_errors };
    }

    inline fn column(self: *const Parser) usize {
        return self.pos - self.line_start;
    }

    fn sourceLabel(self: *const Parser) []const u8 {
        return if (self.source_path.len == 0) "<input>" else self.source_path;
    }

    fn warnLine(self: *const Parser, comptime fmt: []const u8, args: anytype) void {
        log.warn("{s}:{d}:{d}: " ++ fmt, .{ self.sourceLabel(), self.line, self.column() } ++ args);
    }

    inline fn advanceChar(self: *Parser) void {
        self.pos += 1;
        if (self.content[self.pos - 1] == '\n') {
            self.line += 1;
            self.line_start = self.pos;
        }
    }

    inline fn skipInline(self: *Parser, comptime full: bool) void {
        while (self.pos < self.content.len) {
            switch (self.content[self.pos]) {
                ' ', '\t', '\r' => self.advanceChar(),
                '\n' => if (full) self.advanceChar() else break,
                '#' => if (full) self.skipToNewline() else break,
                else => break,
            }
        }
    }

    inline fn skipWhitespace(self: *Parser) void {
        self.skipInline(false);
    }

    inline fn skipWhitespaceAndNewlines(self: *Parser) void {
        self.skipInline(true);
    }

    fn skipToNewline(self: *Parser) void {
        while (self.pos < self.content.len and self.content[self.pos] != '\n') self.pos += 1;
        if (self.pos < self.content.len) self.advanceChar();
    }

    fn skipBadLine(self: *Parser, comptime fmt: []const u8, args: anytype) void {
        self.had_errors.* = true;
        self.warnLine(fmt, args);
        self.skipToNewline();
    }

    inline fn peek(self: *const Parser) ?u8 {
        return if (self.pos < self.content.len) self.content[self.pos] else null;
    }

    inline fn consume(self: *Parser) ?u8 {
        const c = self.peek() orelse return null;
        self.advanceChar();
        return c;
    }

    fn parseSection(self: *Parser) ParseError![]const u8 {
        _ = self.consume();
        self.skipWhitespace();

        const start = self.pos;
        const rest = self.content[start..];
        // Headers are one line: never scan past a newline for the closing ']'.
        const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const close = std.mem.indexOfScalar(u8, rest[0..line_end], ']') orelse return ParseError.InvalidSection;

        const name = std.mem.trim(u8, rest[0..close], " \t\r");
        if (name.len == 0) return ParseError.InvalidSection;
        self.pos = start + close + 1;
        return name;
    }

    fn parseKey(self: *Parser) ParseError![]const u8 {
        self.skipWhitespace();
        const start = self.pos;
        // '\r' is a terminator so CRLF lines cannot leak into the key.
        self.pos = std.mem.indexOfAnyPos(u8, self.content, start, "= \t\n\r") orelse self.content.len;
        const key = self.content[start..self.pos];
        if (key.len == 0) return ParseError.InvalidSyntax;
        if (std.mem.indexOfScalar(u8, key, '.') != null) return ParseError.InvalidSyntax;
        return key;
    }

    fn parseString(self: *Parser) ParseError![]const u8 {
        const quote = self.consume().?;
        var result = std.ArrayList(u8).initCapacity(
            self.allocator,
            32,
        ) catch return ParseError.OutOfMemory;
        while (self.peek()) |c| {
            if (c == quote) {
                _ = self.consume();
                return try result.toOwnedSlice(self.allocator);
            }
            if (c == '\n') return ParseError.InvalidValue;
            if (c == '\\' and quote == '"') {
                _ = self.consume();
                const next = self.consume() orelse return ParseError.InvalidValue;
                try result.append(self.allocator, switch (next) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '\\' => '\\',
                    '"', '\'' => next,
                    else => return ParseError.InvalidValue,
                });
            } else {
                try result.append(self.allocator, c);
                _ = self.consume();
            }
        }
        return ParseError.InvalidValue;
    }

    const max_array_depth = 16;

    fn parseArray(self: *Parser) ParseError!std.ArrayList(Value) {
        self.array_depth += 1;
        defer self.array_depth -= 1;
        if (self.array_depth > max_array_depth) {
            self.warnLine("Array nesting too deep (> {d}), treating as invalid", .{max_array_depth});
            return ParseError.InvalidValue;
        }

        _ = self.consume();
        var array = try std.ArrayList(Value).initCapacity(self.allocator, 8);

        while (true) {
            self.skipWhitespaceAndNewlines();
            if (self.peek() == ']') {
                _ = self.consume();
                break;
            }
            try array.append(self.allocator, try self.parseValue(true));
            self.skipWhitespaceAndNewlines();
            if (self.peek() == ',') _ = self.consume();
        }

        return array;
    }

    fn isDateShaped(raw: []const u8) bool {
        if (raw.len != 10) return false;
        for (raw, 0..) |c, i| {
            switch (i) {
                4, 7 => if (c != '-') return false,
                else => if (!std.ascii.isDigit(c)) return false,
            }
        }
        return true;
    }

    fn looksLikeDecimal(raw: []const u8) bool {
        var start: usize = 0;
        if (raw.len > 0 and raw[0] == '-') start = 1;
        if (start >= raw.len) return false;
        var dot_count: usize = 0;
        var digit_count: usize = 0;
        for (raw[start..]) |c| {
            if (c == '.') {
                dot_count += 1;
            } else if (std.ascii.isDigit(c)) {
                digit_count += 1;
            } else {
                return false;
            }
        }
        return dot_count == 1 and digit_count > 0;
    }

    fn parseBareToken(self: *Parser) ?[]const u8 {
        const start = self.pos;
        // A leading '#' is a color; '#' after the first byte is a comment.
        if (self.peek() == '#') self.pos += 1;
        self.pos = std.mem.indexOfAnyPos(u8, self.content, self.pos, " \t\r\n,;]#") orelse self.content.len;
        const token = self.content[start..self.pos];
        return if (token.len > 0) token else null;
    }

    fn parseBareTokenValue(raw: []const u8) ParseError!Value {
        if (std.mem.eql(u8, raw, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, raw, "false")) return .{ .boolean = false };
        if (isWeightToken(raw)) return .{ .string = raw };
        if (isDateShaped(raw)) return ParseError.InvalidValue;

        if (raw.len > 1 and raw[raw.len - 1] == '%') {
            const f = std.fmt.parseFloat(
                f32,
                raw[0 .. raw.len - 1],
            ) catch return ParseError.InvalidValue;
            if (!std.math.isFinite(f)) return ParseError.InvalidValue;
            return .{ .scalable = types.ScalableValue.percentage(f) };
        }

        if (looksLikeDecimal(raw)) {
            const f = std.fmt.parseFloat(f32, raw) catch return ParseError.InvalidValue;
            if (std.math.isFinite(f)) return .{ .scalable = types.ScalableValue.absolute(f) };
        }

        // Colors require '#' or '0x' so bare hex words like "cafe" stay strings.
        if (hexPrefixLen(raw) != null) {
            if (parseColor(raw)) |color| return .{ .color = color } else |_| {}
            if (raw[0] == '#') return ParseError.InvalidValue;
        }

        if (std.fmt.parseInt(i64, raw, 10)) |int_val| return .{ .integer = int_val } else |_| {
            return .{ .string = raw };
        }
    }

    fn parseBareValues(self: *Parser, in_array: bool) ParseError!Value {
        var items: std.ArrayList(Value) = .empty;

        while (true) {
            self.skipWhitespace();
            const nxt = self.peek() orelse break;
            if (nxt == '\n' or nxt == ';') break;
            if (nxt == '#' and items.items.len > 0) break;
            const token = self.parseBareToken() orelse break;
            try items.append(self.allocator, try parseBareTokenValue(token));
            if (in_array) break;
            self.skipWhitespace();
            if (self.peek() == ',') _ = self.consume();
        }

        if (items.items.len == 0) return ParseError.InvalidValue;
        if (items.items.len == 1) {
            return items.swapRemove(0);
        }
        return .{ .array = .{ .list = items } };
    }

    fn parseValue(self: *Parser, in_array: bool) ParseError!Value {
        self.skipWhitespace();
        const c = self.peek() orelse return ParseError.InvalidValue;
        if (c == '{') return ParseError.InvalidValue;
        if (c == '[') return .{ .array = .{ .list = try self.parseArray() } };
        if (c == '"' or c == '\'') return .{ .string = try self.parseString() };
        return self.parseBareValues(in_array);
    }

    fn skipLineEnd(self: *Parser, c: ?u8) void {
        switch (c orelse return) {
            '\n' => _ = self.consume(),
            '#' => self.skipToNewline(),
            else => {},
        }
    }

    fn pairFailed(self: *Parser, err: ParseError, key: []const u8) void {
        self.had_errors.* = true;
        if (key.len > 0)
            self.warnLine("invalid value for key '{s}': {s} (got {s})", .{ key, expectedForm(err), @errorName(err) })
        else
            self.warnLine("invalid value: {s} (got {s})", .{ expectedForm(err), @errorName(err) });
        self.skipToNewline();
    }

    fn parsePairs(self: *Parser, section: *Section) ParseError!void {
        const key = self.parseKey() catch |err| {
            self.pairFailed(err, "");
            return;
        };
        self.skipWhitespace();
        var value: Value = .{ .boolean = true };
        if (self.peek() == '=') {
            _ = self.consume();
            value = self.parseValue(false) catch |err| {
                self.pairFailed(err, key);
                return;
            };
        }

        try insertOrAccumulate(self.allocator, section, key, value, self.line, self.sourceLabel());
        self.skipWhitespace();
        self.advanceAfterPair(key);
    }

    fn advanceAfterPair(self: *Parser, key: []const u8) void {
        const next = self.peek();
        if (next == ';') _ = self.consume();
        self.skipWhitespace();
        const trail = self.peek();
        if (trail != '\n' and trail != '#' and trail != null) {
            self.skipBadLine("unexpected character after pair (key '{s}')", .{key});
            return;
        }
        self.skipLineEnd(trail);
    }
};

pub fn parse(allocator: std.mem.Allocator, content: []const u8, source_path: []const u8) !Document {
    var doc = Document.init(allocator);

    var p = Parser.init(allocator, content, &doc.had_errors);
    p.source_path = source_path;
    var current_section: *Section = &doc.root;

    while (p.pos < p.content.len) {
        p.skipWhitespace();
        const c = p.peek() orelse break;

        if (c == '\n' or c == '#') {
            p.skipLineEnd(c);
            continue;
        }

        if (c == '[') {
            if (p.pos + 1 < p.content.len and p.content[p.pos + 1] == '[') {
                p.skipBadLine("array-of-tables header '[[...]]' unsupported", .{});
                continue;
            }
            const section_name = p.parseSection() catch |err| {
                p.skipBadLine("invalid section header: {s} (got {s})", .{ expectedForm(err), @errorName(err) });
                continue;
            };

            // Duplicate headers keep filling the existing section so keys accumulate.
            const gop = try doc.sections.getOrPut(section_name);
            if (!gop.found_existing) gop.value_ptr.* = .{ .name = section_name };
            current_section = gop.value_ptr;
            continue;
        }

        try p.parsePairs(current_section);
    }

    return doc;
}
