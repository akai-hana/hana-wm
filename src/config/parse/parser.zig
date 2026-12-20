//! Config document model and dialect reader for hana's TOML-like format.
//! Accepted: flat [sections], key = value (or bare key = true), integers,
//! booleans, quoted strings, arrays, colors, scalable values, # comments;
//! duplicate keys accumulate into arrays. Inline tables, dotted keys,
//! array-of-tables, dates, multiline strings and unknown escapes are rejected.
const std = @import("std");
const log = std.log.scoped(.parser);
const types = @import("types");

/// Error set shared by the dialect reader, the duplicate-key policy, and
/// the cross-file merge. Error VALUES (`error.InvalidValue` etc.) are
/// global in Zig; only code that names the set as a type imports this module.
pub const ParseError = error{
    InvalidSyntax,
    InvalidSection,
    InvalidValue,
    InvalidColor,
    OutOfMemory,
};

/// A parsed value.
///
/// Deliberately carries NO source span: the section already records the
/// source line of every key it inserted (`Entry.line`), and that is the line
/// a user needs -- a knob error is reported against a KEY PATH inside a
/// section, and every diagnostic reaches the section that owns the key.
/// Putting a line/column on each of the six union variants would mean 30
/// construction sites carrying it, plus every synthesizing method, all to
/// report a number already available one level up.
pub const Value = union(enum) {
    integer: i64,
    boolean: bool,
    string: []const u8,
    // A list of values. `accumulated` is true only for arrays formed by
    // duplicate-key accumulation (`accumulate`): scalar reads then implement
    // "later declaration wins" (the latest value is the LAST element) while
    // array consumers see the full accumulation. A *literal* array (a `[...]`
    // bracket list or a bare multi-token spelling) is `accumulated == false`:
    // it is never a scalar -- `resolveColorExpr` owns it as a color-mix and
    // array consumers read it as-is. Keeps "genuinely duplicated keys"
    // distinct from "one author wrote a list".
    array: struct { list: std.ArrayList(Value), accumulated: bool = false },
    color: types.Color,
    scalable: types.ScalableValue,

    // Scalar reads resolve through the last element ONLY for accumulated
    // duplicate arrays (later declaration wins). A literal array is not a
    // scalar, so it yields null here and callers fall back to their own
    // array handling. Not `inline` because recursion into an accumulated
    // duplicate array is rejected.
    fn lastScalar(self: Value) ?Value {
        return switch (self) {
            .array => |arr| if (arr.accumulated and arr.list.items.len > 0)
                arr.list.items[arr.list.items.len - 1].lastScalar()
            else
                null,
            else => self,
        };
    }
    // Generic scalar accessor: dispatches to the matching variant tag via
    // comptime. Handles `asScalable`'s integer-widening as a comptime branch.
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
            // A bare number arrives as `integer` (`dpi = 144`) or, with a
            // fraction, as `scalable` (`dpi = 144.0`). Both mean the same
            // knob, so both widen.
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
    /// One entry per declared key, in document order. This array IS the
    /// section: one place per key, so there is no second copy to keep in
    /// step. A section holds tens of keys and is read only during a config
    /// load, so the linear scan costs a comparison or two, and iteration is
    /// document order for free. Nothing to allocate up front: the array
    /// grows as keys are inserted.
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    // The section header this Section belongs to ("" for the root pairs that
    // have no header). Filled by parse(); merged sections carry their source
    // name through the shared-value merge.
    name: []const u8 = "",
    /// Duplicate-accumulate exemptions: the (section, key) pairs where
    /// accumulating duplicate declarations is the point (bind tables, rule
    /// tables), so a scalar read of an array must not warn "later wins".
    /// The parser stays fragment-agnostic: the list is empty at parse time
    /// and installed on every section by `Document.installAccumulateExempt`
    /// (config.zig passes the composed union) before the first `get`.
    accumulate_exempt: []const types.SectionKey = &.{},

    /// What the parser knows about one declared key.
    pub const Entry = struct {
        key: []const u8,
        /// The live value: duplicate declarations accumulate INTO this field
        /// (see insertOrAccumulate), so it is the one place a key's value
        /// lives -- there is no second copy in a map to keep in step.
        value: Value,
        /// Source line of the FIRST declaration; feeds the unrecognized-key
        /// and duplicate-key diagnostics (best-effort).
        line: usize = 0,
        /// File the FIRST declaration came from; feeds the same diagnostics
        /// as `line`, so a key that an include/theme file contributed names
        /// THAT file. Borrows like `key`/`value`: parse labels it with the
        /// parser's source label and the merge passes the origin slice
        /// through, both outliving the document. "" only for entries built
        /// without one; diagnostics then label it "<input>".
        file: []const u8 = "",
        /// Read by get()/getAs()/markConsumed, or visited by
        /// orderedIterator(). A key no reader examined is reported by
        /// warnUnconsumed (almost always a typo in the key name).
        consumed: bool = false,
        /// Declared more than once across the duplicate / cross-file merge
        /// paths. Distinct from a single literal array value like
        /// `layouts = [...]`: only genuine duplicate declarations accumulate,
        /// and only those warn when read as a scalar.
        duplicated: bool = false,
        /// Already warned about for a scalar-duplicate read, so each
        /// section+key pair warns at most once.
        scalar_dup_warned: bool = false,
    };

    /// Index of `key`'s entry, or null. The one lookup every method below is
    /// built on.
    fn indexOf(self: *const Section, key: []const u8) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.key, key)) return i;
        }
        return null;
    }

    /// File label for an entry's diagnostics: "<input>" when the entry was
    /// built without one, matching the parser's own per-line source label.
    fn fileLabel(e: Entry) []const u8 {
        return if (e.file.len == 0) "<input>" else e.file;
    }

    // Iterates pairs in document (insertion) order; deterministic. Values
    // are the live (possibly accumulated) values. Every key the walk visits
    // is marked consumed, so a section read this way needs no separate
    // markConsumed prologue: the walk itself is the read.
    pub fn orderedIterator(self: *Section) OrderedIterator {
        return .{ .section = self, .idx = 0 };
    }

    // Records `key` as recognised so it won't be reported by warnUnconsumed.
    // Called by get()/getAs() and OrderedIterator.next(); nothing else needs it.
    pub fn markConsumed(self: *Section, key: []const u8) void {
        const i = self.indexOf(key) orelse return;
        self.entries.items[i].consumed = true;
    }

    // Warns about every key never examined via get()/getAs()/markConsumed();
    // typically a typo in the key name, since the parser accepts it silently.
    // Names the source file:line so a large config's typos are findable AND an
    // include file's typos name that file. Iterates `entries` (document
    // order), so warnings are deterministic and O(n).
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

    // A key that accumulated duplicate declarations reads as an array, but a
    // scalar request resolves to the last declaration. Warn once (per
    // section+key) so silent last-wins isn't a surprise -- except in the
    // sections where accumulated arrays ARE the point: the fragment-declared
    // exemption list (bind tables, rule tables) plus the root `include` key.
    /// Takes the entry's index rather than its key: the caller has just
    /// located it, and a second scan for the same key would be pure waste.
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
        // Root pairs (no section header) warn under a "[root]" label.
        log.warn(
            "Duplicate key '{s}' in section [{s}] accumulates into an array ({d} declarations, first at {s}:{d}); scalar reads use the last value",
            .{ e.key, if (self.name.len == 0) "root" else self.name, e.value.array.list.items.len, fileLabel(e.*), e.line },
        );
    }

    // Generic typed getter: dispatches to `Value.asScalar` (which owns the
    // last-declaration descent), plus the array view for sequence reads.
    pub fn getAs(self: *Section, comptime T: type, key: []const u8) ?T {
        const v = self.get(key) orelse return null;
        return switch (T) {
            []const Value => v.asArray(),
            else => v.asScalar(T),
        };
    }

    // `getAs` that also diagnoses a present-but-wrong-typed value, so a
    // knob silently keeping its default is never a surprise. Fires once per
    // read (schema.applyAll reads each knob's key exactly once). The
    // accumulated-duplicate case is already covered by get's
    // warnScalarDuplicate; a single literal array at a scalar knob warns
    // here as a wrong type.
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

/// What the reader was looking for when it gave up, in the reader's own terms.
///
/// Error NAMES alone ("InvalidValue") tell a user which bucket to blame and
/// nothing about what to write instead, and this dialect is hand-written, so
/// the accepted forms are a deliberate list that a user cannot infer from the
/// error. Each variant states the form it was parsing. OutOfMemory is absent
/// on purpose: it is a retryable allocator failure, and no amount of
/// "expected" text helps.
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
        i64 => "a number",
        f32 => "a number",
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

// Iterates a section's pairs in document (insertion) order. Values are
// read from the live entry, so accumulated duplicates are seen in full.
// Marks each key consumed as it hands it over (see orderedIterator).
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
    /// Document-global color palette: the reserved palette variable names
    /// (see `palette_var_names`) declared anywhere in the load, parsed as
    /// literal colors. Any color-valued knob may reference them by their
    /// full knob name (e.g. `border_focused = primary_color`) from any
    /// section. Populated by `collectPalette` once all includes are merged,
    /// so "later declaration wins" matches every other knob.
    palette: std.StringHashMap(types.Color),
    /// Set when any line in this document was warn-and-skipped, or when a
    /// whole file it represents was skipped during the load's merge.
    /// config.zig turns a had_errors merged document into
    /// error.ConfigParseFailed so a broken config can't silently partial-load.
    had_errors: bool = false,
    /// Embedded fallback sections for absent subsystems are not user mistakes.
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

    /// Installs the fragment-declared duplicate-accumulate exemptions (see
    /// `Section.accumulate_exempt`) on the root and every section. Called
    /// once on the finished (merged) document, before the first `get`: all
    /// sections exist by then, and none is created afterwards.
    pub fn installAccumulateExempt(self: *Document, exempt: []const types.SectionKey) void {
        self.root.accumulate_exempt = exempt;
        var it = self.sections.valueIterator();
        while (it.next()) |sec| sec.accumulate_exempt = exempt;
    }
};

/// The named color-palette slots a theme declares once and any color-valued
/// knob may reference by full name (`border_focused = primary_color`).
/// `primary_color` doubles as the bar's default accent knob; the other three
/// are pure palette declarations currently consumed by the fallback chain
/// and the theme's `[bar.properties]` entries. `pub` because the palette
/// collection lives in color.zig (the color sub-language's home).
pub const palette_var_names = [_][]const u8{
    types.palette_primary_color,
    types.palette_secondary_color,
    types.palette_alternative_color,
    types.palette_text_color,
};

/// Pre-reserve the document's section map so a typical document (theme + 7
/// core sections) builds without rehashing.
const document_sections_reserve: usize = 8;

// Duplicate-key accumulation policy: shared by the dialect reader's
// pair parser (within one file) and the cross-file merge below
// (`mergeDocumentsInto`), so both paths apply the identical later-wins semantics.

// Wraps `old_val` in a fresh accumulated array if it isn't one already, so
// callers can append into it. This array represents duplicate-key
// accumulation (later declaration wins), unlike parse-time literal arrays.
pub fn ensureArray(allocator: std.mem.Allocator, old_val: *Value) !void {
    if (old_val.* == .array) {
        old_val.array.accumulated = true;
        return;
    }
    var arr = try std.ArrayList(Value).initCapacity(allocator, 1);
    arr.appendAssumeCapacity(old_val.*);
    old_val.* = .{ .array = .{ .list = arr, .accumulated = true } };
}

// Accumulates `incoming` into `old_val`. An array-valued `incoming` is
// flattened. Values are SHARED, never copied: all documents in a load share
// one arena. Scalar getters resolve to the LAST element (later files win);
// asArray sees the full accumulation so keybindings, `include`, `layouts`,
// etc. chain. The result is always an ACCUMULATED array (genuinely
// duplicated keys), keeping literal arrays (bracket lists) distinct: scalar
// later-wins applies to accumulated arrays only.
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

// Inserts `value` under `key`, or -- for a duplicate key -- accumulates both
// values into an array rather than overwriting. Shared by the within-file
// pair parser (parsePairs) and the cross-file section merge
// (mergeSectionsInto), so both paths apply the identical duplicate policy:
// scalar reads later resolve to the LAST declaration (later file wins), array
// reads see the full accumulation, and the key is recorded as duplicated for
// the scalar-read warning. `line`/`file` are the source location involved
// when the key is FIRST inserted; duplicate declarations keep the original
// location (a cross-file duplicate reports the first file's line).
pub fn insertOrAccumulate(
    allocator: std.mem.Allocator,
    section: *Section,
    key: []const u8,
    value: Value,
    line: usize,
    file: []const u8,
) !void {
    if (section.indexOf(key)) |i| {
        // A duplicate accumulates into the entry's value, so the array a
        // scalar read later resolves to is built in place.
        const e = &section.entries.items[i];
        try accumulate(allocator, &e.value, value);
        e.duplicated = true;
    } else {
        try section.entries.append(allocator, .{ .key = key, .value = value, .line = line, .file = file });
    }
}

// Cross-file document merging: an overlay document folds into a base with
// the same duplicate-key semantics as within one file, through
// `insertOrAccumulate`. Keys and values are SHARED (one arena per load),
// never copied -- see the ownership model above.

// Merges `src`'s pairs into `dst`; duplicate keys accumulate into arrays,
// exactly as within one file: a keybinding in two files runs both actions.
// `src` is unmodified. Keys and values are shared (arena), so nothing is
// copied or freed.
fn mergeSectionsInto(allocator: std.mem.Allocator, dst: *Section, src: *const Section) !void {
    // Raw entry iteration on purpose, NOT orderedIterator(): walking with the
    // iterator marks keys consumed on `src`, and a section dst does not have
    // yet is copied over WITH its entries and their flags -- which would
    // silence warnUnconsumed for every key an include file contributes.
    for (src.entries.items) |e| {
        try insertOrAccumulate(allocator, dst, e.key, e.value, e.line, e.file);
    }
}

// Merges `src` into `dst`; duplicate keys accumulate into arrays rather than
// overwriting, equivalent to writing all pairs in one file. Parse-error state
// propagates so a merged document reports a failure when ANY contributing
// file had errors.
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
            // Share the section as-is: both documents live in the same
            // arena, and nothing is freed until the load's reset.
            try dst.sections.put(name, entry.value_ptr.*);
        }
    }
}

/// Core parser for a `(weight:DIGITS[%])` prefix at the head of `s`, where `s`
/// is the token with any leading `+` already stripped. Returns the weight and
/// the index just past the closing `)`; null when `s` does not open with a
/// well-formed weight marker. All three weight helpers are expressed on top of
/// this so the marker grammar is spelled exactly once.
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

/// True when `raw` is a whole weight-marker token (`+(weight:50%)`,
/// `(weight:50%)`, or the `%`-less `(weight:50)`) rather than a value. Kept
/// syntax-only so the bare-token interpreter can classify a `%`-suffixed
/// weight token as a string before the generic percentage branch mistakes its
/// non-numeric prefix for an invalid ratio and errors the whole line.
pub fn isWeightToken(raw: []const u8) bool {
    return weightFromToken(raw) != null;
}

/// The weight (0-100) carried by a whole weight-marker token; null when `raw`
/// is not one. `+(weight:N%)` annotates the operand RIGHT after the `+`; the
/// operand at the head of the chain absorbs the remaining weight. Test seam:
/// pure parse core pinned by parser_test.
pub fn weightFromToken(raw: []const u8) ?u32 {
    const s = if (raw.len > 0 and raw[0] == '+') raw[1..] else raw;
    const p = parseWeightPrefix(s) orelse return null;
    if (p.end != s.len) return null;
    return p.weight;
}

/// Splits a `+`-separated chain part like `(weight:25%)secondary_color` into
/// its weight annotation and the operand it annotates. A part with no
/// annotation yields weight null and the part unchanged.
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

/// Parses a color token into a packed `Color`.
/// Six hex digits are opaque `RRGGBB` with `explicit_alpha = false`; eight are
/// `RRGGBBAA`, whose trailing alpha byte is moved to the high byte and flagged
/// as explicit so the renderer can tell `#RRGGBB` from `#RRGGBBFF`.
/// Test seam: pure parse core pinned by parser_test.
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
    /// Position of the first byte of the current line, so diagnostics can
    /// report a column (`pos - line_start`). Reset whenever a newline is
    /// consumed by any scanner.
    line_start: usize = 0,
    /// Owning Document's had_errors flag; set whenever a line is warn-and-
    // skipped so the load can fail on broken configs.
    had_errors: *bool,
    /// File path named in every per-line diagnostic; "" = in-memory input.
    source_path: []const u8 = "",
    // Current nested-array depth, checked against max_array_depth so a
    // pathologically deep literal can't exhaust the stack. Config is locally
    // authored and trusted, so this is a defensive backstop.
    array_depth: usize = 0,

    fn init(allocator: std.mem.Allocator, content: []const u8, had_errors: *bool) Parser {
        return .{ .allocator = allocator, .content = content, .pos = 0, .line = 1, .had_errors = had_errors };
    }

    // Zero-based column of the current scan position within its line.
    inline fn column(self: *const Parser) usize {
        return self.pos - self.line_start;
    }

    // "<input>" when no source file is named (in-memory/embedded inputs).
    fn sourceLabel(self: *const Parser) []const u8 {
        return if (self.source_path.len == 0) "<input>" else self.source_path;
    }

    // Per-line diagnostic prefixed with file:line:column.
    fn warnLine(self: *const Parser, comptime fmt: []const u8, args: anytype) void {
        log.warn("{s}:{d}:{d}: " ++ fmt, .{ self.sourceLabel(), self.line, self.column() } ++ args);
    }

    // Advances one byte. A newline also bumps the line counter and resets
    // `line_start` (see the field docs); every scanner consumes characters
    // through here so the bookkeeping never drifts.
    inline fn advanceChar(self: *Parser) void {
        self.pos += 1;
        if (self.content[self.pos - 1] == '\n') {
            self.line += 1;
            self.line_start = self.pos;
        }
    }

    // Skips whitespace up to the next payload char; `comptime full` selects the
    // narrower scan (inline whitespace only) or the full inter-token run (also
    // newlines and comments). Two comptime-flagged arms of one skipper.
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

    // Skips inline whitespace (' ', '\t', '\r') only; a newline or comment
    // stops the scan.
    inline fn skipWhitespace(self: *Parser) void {
        self.skipInline(false);
    }

    // Skips whitespace, newlines, and comments (the full inter-token run
    // consumed inside arrays and at line starts).
    inline fn skipWhitespaceAndNewlines(self: *Parser) void {
        self.skipInline(true);
    }

    fn skipToNewline(self: *Parser) void {
        while (self.pos < self.content.len and self.content[self.pos] != '\n') self.pos += 1;
        if (self.pos < self.content.len) self.advanceChar();
    }

    // Flags the document as errored, warns about the offending line, and
    // discards to the next newline: the shared recoverable-error recovery.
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
        _ = self.consume(); // '['
        self.skipWhitespace();

        const start = self.pos;
        const rest = self.content[start..];
        // A section header is one line: look for the closing ']' only up to
        // the next newline, so a malformed header cannot scan the rest of the
        // file and a ']' on a later line is still rejected.
        const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const close = std.mem.indexOfScalar(u8, rest[0..line_end], ']') orelse return ParseError.InvalidSection;

        const name = std.mem.trim(u8, rest[0..close], " \t\r");
        if (name.len == 0) return ParseError.InvalidSection;
        self.pos = start + close + 1; // past ']'; no newline was skipped
        return name;
    }

    fn parseKey(self: *Parser) ParseError![]const u8 {
        self.skipWhitespace();
        const start = self.pos;
        // '\r' joins the break set so a bare key on a CRLF file (e.g.
        // a `[workspace.rules]` class name) can't soak up the
        // carriage return and silently mismatch rule targets.
        self.pos = std.mem.indexOfAnyPos(u8, self.content, start, "= \t\n\r") orelse self.content.len;
        // A slice into `content` (arena-backed by the caller), like every
        // parsed string: nothing is duped or freed.
        const key = self.content[start..self.pos];
        if (key.len == 0) return ParseError.InvalidSyntax;
        // Dotted key (`a.b = 1`): rejected per the header contract. The reader
        // has no dotted-key namespace -- dotted NAMES only exist as section
        // headers ([a.b]) -- so a dot here is always a typo'd path.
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

    // Maximum nested-array depth accepted by parseArray (see array_depth doc comment).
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

    // True when `raw` has the exact `dddd-dd-dd` date shape (e.g.
    // "2024-01-01"): ten bytes, digits everywhere except '-' at index 4 and
    // 7. Shape only -- 2024-13-45 is rejected too (there is no date type to
    // validate against, which is exactly why the shape is rejected at all).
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

    // True when `raw` is an optionally-signed bare decimal literal: digits,
    // exactly one '.', at least one digit (e.g. "2.5", "-0.3"). Whole numbers
    // and malformed tokens return false, falling through to the existing
    // color/integer/string handling in `parseValue`.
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

    // Scans a single bare (unquoted) token. Stops at whitespace, newline,
    // ',', ';', ']', and any '#' that is not the first character (a comment
    // start). A leading '#' is allowed so unquoted `#RRGGBB` colors parse as
    // colors rather than being mistaken for a comment.
    fn parseBareToken(self: *Parser) ?[]const u8 {
        const start = self.pos;
        // Consume a leading '#' unconditionally; it is only a comment marker
        // after the first character.
        if (self.peek() == '#') self.pos += 1;
        self.pos = std.mem.indexOfAnyPos(u8, self.content, self.pos, " \t\r\n,;]#") orelse self.content.len;
        const token = self.content[start..self.pos];
        return if (token.len > 0) token else null;
    }

    // Interprets a single bare token as a Value. Every scalar form a bare
    // token can take is handled here: boolean, percentage, decimal, color,
    // integer, with the unrecognised-token string fallback last.
    fn parseBareTokenValue(raw: []const u8) ParseError!Value {
        if (std.mem.eql(u8, raw, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, raw, "false")) return .{ .boolean = false };

        // A weight-marker token (`+(weight:50%)`) must survive the tokenizer
        // as a string for the color-mix resolver: the trailing '%' would
        // otherwise fall into the percentage branch below and, having a
        // non-numeric prefix, error the whole line.
        if (isWeightToken(raw)) return .{ .string = raw };

        // Date-shaped bare token (`d = 2024-01-01`): rejected per the header
        // contract. The reader has no date type; without this guard the string
        // fallback would silently swallow a date as a valid string.
        if (isDateShaped(raw)) return ParseError.InvalidValue;

        if (raw.len > 1 and raw[raw.len - 1] == '%') {
            const f = std.fmt.parseFloat(
                f32,
                raw[0 .. raw.len - 1],
            ) catch return ParseError.InvalidValue;
            if (!std.math.isFinite(f)) return ParseError.InvalidValue;
            return .{ .scalable = types.ScalableValue.percentage(f) };
        }

        // Bare decimal (no '%' suffix), e.g. `border_width = 2.5`: parsed as
        // an absolute ScalableValue so such fields don't keep their struct
        // default for lacking a '%'. Whole numbers stay integers so
        // asInt()/asBool() consumers are unaffected.
        if (looksLikeDecimal(raw)) {
            const f = std.fmt.parseFloat(f32, raw) catch return ParseError.InvalidValue;
            if (std.math.isFinite(f)) return .{ .scalable = types.ScalableValue.absolute(f) };
        }

        // Colors require '#' or '0x' prefix: bare all-hex identifiers
        // (e.g. "dead", "cafe") must parse as strings, not colors.
        if (hexPrefixLen(raw) != null) {
            if (parseColor(raw)) |color| return .{ .color = color } else |_| {}
            if (raw[0] == '#') return ParseError.InvalidValue;
        }

        if (std.fmt.parseInt(i64, raw, 10)) |int_val| return .{ .integer = int_val } else |_| {
            // Not a color/integer/boolean/percentage: an unquoted bare string,
            // so layout or action names without quotes parse without error.
            // `raw` is a slice into `content`; nothing is duped.
            return .{ .string = raw };
        }
    }

    // Parses a bare (unquoted) value: one token is a scalar; two or more
    // (whitespace/commas) form an array, e.g. `segments = workspaces layout
    // clock` -> ["workspaces","layout","clock"] or `icons = #ac3232, #52263e`
    // -> [0xac3232, 0x52263e]. Inside `[...]` one token is consumed (commas
    // belong to parseArray); semicolons are likewise left to the pair parser.
    fn parseBareValues(self: *Parser, in_array: bool) ParseError!Value {
        var items: std.ArrayList(Value) = .empty;

        while (true) {
            self.skipWhitespace();
            const nxt = self.peek() orelse break;
            if (nxt == '\n' or nxt == ';') break;
            // A '#' following a token is a comment; a leading '#' (no token
            // collected yet) starts a color literal instead.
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
        // Literal array (one declaration): `accumulated` stays false so a
        // scalar read never descends into it and color reads treat it as a
        // mix unit.
        return .{ .array = .{ .list = items } };
    }

    fn parseValue(self: *Parser, in_array: bool) ParseError!Value {
        self.skipWhitespace();
        const c = self.peek() orelse return ParseError.InvalidValue;

        // Inline table at the value head (`x = { a = 1 }`): rejected per the
        // header contract. Without this arm the '{' would tokenize as a bare
        // token and the whole line would silently become a string array.
        if (c == '{') return ParseError.InvalidValue;

        if (c == '[') return .{ .array = .{ .list = try self.parseArray() } };
        if (c == '"' or c == '\'') return .{ .string = try self.parseString() };

        return self.parseBareValues(in_array);
    }

    // Advances past a trailing newline or comment character at line end.
    fn skipLineEnd(self: *Parser, c: ?u8) void {
        switch (c orelse return) {
            '\n' => _ = self.consume(),
            '#' => self.skipToNewline(),
            else => {},
        }
    }

    // Reports one malformed pair: warn against `key` when it parsed (so a
    // user sees WHICH key has the bad value), warn generically when even the
    // key failed, then skip to the next line so the document loop continues.
    fn pairFailed(self: *Parser, err: ParseError, key: []const u8) void {
        self.had_errors.* = true;
        if (key.len > 0)
            self.warnLine("invalid value for key '{s}': {s} (got {s})", .{ key, expectedForm(err), @errorName(err) })
        else
            self.warnLine("invalid value: {s} (got {s})", .{ expectedForm(err), @errorName(err) });
        self.skipToNewline();
    }

    // Parses one `key = value` pair (or bare `key` flag), inserts it, and
    // consumes the trailing syntax. The document loop in `parse` re-invokes
    // this for each further pair on the following line; a malformed pair is
    // warned-and-skipped to the next line so recovery returns to that loop.
    fn parsePairs(self: *Parser, section: *Section) ParseError!void {
        const key = self.parseKey() catch |err| {
            self.pairFailed(err, "");
            return;
        };
        self.skipWhitespace();
        var value: Value = .{ .boolean = true }; // bare `key` shorthand: `key = true`
        if (self.peek() == '=') {
            _ = self.consume();
            value = self.parseValue(false) catch |err| {
                self.pairFailed(err, key);
                return;
            };
        }

        // Duplicate key: accumulate both values into an array rather
        // than overwriting, so a keybinding can bind multiple actions:
        //
        //   Mod+Shift+1 = "move_to_workspace_1"
        //   Mod+Shift+1 = "toggle_tag_1"
        //
        // parseKeybindings treats array values as sequences; scalar
        // reads of a repeated key resolve to the last declaration.
        try insertOrAccumulate(self.allocator, section, key, value, self.line, self.sourceLabel());
        self.skipWhitespace();
        self.advanceAfterPair(key);
    }

    // Advances past the end of one pair: an optional ';' terminator, trailing
    // whitespace, and any line-end comment or newline. `key` names the pair
    // for the unexpected-character diagnostic.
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

/// Parses `content` into a Document. The caller must back `allocator` with a
/// load-scoped arena: string values alias `content` (and the arena for
/// escaped strings/arrays), merging shares values across documents, and a
/// parse/merge error abandons the partial document to the arena reset. The
/// Document owns nothing; `content` must stay alive (arena-backed) until the
/// arena reset. `source_path` is the file this content came from, named in
/// every per-line diagnostic AND recorded on every entry it inserts (the
/// section-level diagnostics later name that file:line too; "" for
/// in-memory/embedded inputs, which both label "<input>").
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
            // TOML array-of-tables headers ([[name]]) are unsupported. Reject
            // them with a clear warning instead of silently treating them as a
            // plain [name] section and then misparsing the trailing ']' as a
            // key (parseSection consumes just one '[').
            if (p.pos + 1 < p.content.len and p.content[p.pos + 1] == '[') {
                p.skipBadLine("array-of-tables header '[[...]]' unsupported", .{});
                continue;
            }
            const section_name = p.parseSection() catch |err| {
                p.skipBadLine("invalid section header: {s} (got {s})", .{ expectedForm(err), @errorName(err) });
                continue;
            };

            // Duplicate section header: keep filling the existing section so
            // duplicate keys accumulate as if the blocks were one section,
            // consistent with the cross-file merge path.
            const gop = try doc.sections.getOrPut(section_name);
            if (!gop.found_existing) gop.value_ptr.* = .{ .name = section_name };
            current_section = gop.value_ptr;
            continue;
        }

        try p.parsePairs(current_section);
    }

    return doc;
}
