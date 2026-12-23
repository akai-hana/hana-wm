//! TOML-subset parser tests: the deterministic in-memory Document layer the
//! config loader and knob engine consume. These exercise the raw parser
//! (parse, mergeDocumentsInto, parseColor) without touching config loading,
//! keeping them hermetic and fast. Every parse lives in a per-test arena,
//! matching the load-scoped arena the real config pipeline uses.

const std = @import("std");
const testing = std.testing;

// The tests deliberately feed the parser invalid input, which emits
// warn-level diagnostics; the test runner captures std.log output in the
// diagnostics bag without printing it, so this stays quiet on success.
const parser = @import("parser");
const parse_value = @import("value");
const color = @import("color");
const types = @import("types");

/// Parses into the caller's arena (like the load-scoped arena the real config
/// pipeline uses); the caller owns the arena and frees it after use. Named
/// "<test>" so diagnostics identify the source.
fn parse(a: std.mem.Allocator, src: []const u8) !parser.Document {
    return parser.parse(a, src, "<test>");
}

test "parses root + named sections into a flat Document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\str_key = "hello"
        \\num = 42
        \\flag = true
        \\[general]
        \\width = 800
        \\name = "hana"
        \\[general]
        \\extra = 1.5
    );

    // Root-level keys land on the root section.
    try testing.expectEqualStrings("hello", parse_value.asScalar(doc.root.get("str_key").?, []const u8).?);
    try testing.expectEqual(@as(i64, 42), parse_value.asScalar(doc.root.get("num").?, i64).?);
    try testing.expectEqual(true, parse_value.asScalar(doc.root.get("flag").?, bool).?);

    // Named sections, including duplicate headers collapsing into one.
    const general = doc.sections.getPtr("general").?;
    try testing.expectEqual(@as(i64, 800), parse_value.asScalar(general.get("width").?, i64).?);
    try testing.expectEqualStrings("hana", parse_value.asScalar(general.get("name").?, []const u8).?);
    // Bare decimals parse as absolute ScalableValues, not strings.
    const extra = general.get("extra").?;
    try testing.expectEqual(@as(f32, 1.5), parse_value.asScalar(extra, types.ScalableValue).?.value);
    try testing.expect(!parse_value.asScalar(extra, types.ScalableValue).?.is_percentage);
}

test "double-quoted strings resolve escapes; single-quoted pass through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(), "a = \"line1\\nline2\\ttab\"\n" ++ "b = 'raw\\nnot-an-escape'\n");

    try testing.expectEqualStrings("line1\nline2\ttab", parse_value.asScalar(doc.root.get("a").?, []const u8).?);
    // TOML literal strings keep backslashes verbatim.
    try testing.expectEqualStrings("raw\\nnot-an-escape", parse_value.asScalar(doc.root.get("b").?, []const u8).?);
}

test "missing key / missing section yield absent, not panic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(), "present = 1\n");
    try testing.expect(doc.root.get("absent") == null);
    try testing.expect(doc.sections.getPtr("nope") == null);
}

test "parseColor accepts 6/8-digit forms and rejects other lengths" {
    try testing.expectEqual(types.argb(0xFF_FFFFFF), try parser.parseColor("0xFFFFFF"));
    try testing.expectEqual(types.argb(0xFF_61AFEF), try parser.parseColor("#61AFEF"));
    try testing.expectEqual(types.argb(0xFF_0000FF), try parser.parseColor("#0000ff"));
    try testing.expectEqual(types.argb(0xFF_123456), try parser.parseColor("123456"));
    // 8-digit spellings are RRGGBBAA; the trailing alpha moves to the high byte.
    try testing.expectEqual(types.Color.rgba(0xFF_FFFFFF), try parser.parseColor("0xFFFFFFFF"));
    try testing.expectEqual(types.Color.rgba(0x80_0000FF), try parser.parseColor("#0000FF80"));
    try testing.expectEqual(types.Color.rgba(0x00_0D0D14), try parser.parseColor("0d0d1400"));
    try testing.expectError(error.InvalidColor, parser.parseColor("0xFFF"));
    try testing.expectError(error.InvalidColor, parser.parseColor("0xFFFFF"));
    try testing.expectError(error.InvalidColor, parser.parseColor("0xFFFFFFF"));
    try testing.expectError(error.InvalidColor, parser.parseColor(""));
    try testing.expectError(error.InvalidColor, parser.parseColor("zzz"));
}

test "colorFromValue: bare 6-digit RGB and 8-digit RGBA hex" {
    // A bare 6-digit number is #RRGGBB hex; 8 digits are #RRGGBBAA. Any other
    // bare integral value in a color context is rejected instead of silently
    // coerced to a decimal color.
    try testing.expectEqual(types.argb(0xFF_112233), color.colorFromValue(.{ .integer = 112233 }).?);
    try testing.expectEqual(types.argb(0xFF_999999), color.colorFromValue(.{ .integer = 999999 }).?);
    try testing.expect(color.colorFromValue(.{ .integer = 300 }) == null);
    try testing.expect(color.colorFromValue(.{ .integer = 1677721 }) == null); // 7 digits
    try testing.expectEqual(types.Color.rgba(0x44_112233), color.colorFromValue(.{ .integer = 11223344 }).?); // 8 digits
    try testing.expectEqual(types.Color.rgba(0x99_999999), color.colorFromValue(.{ .integer = 99999999 }).?); // 8 digits
    try testing.expect(color.colorFromValue(.{ .integer = -1 }) == null);
    // The .color and string forms are unchanged.
    try testing.expectEqual(types.argb(0x61AFEF), color.colorFromValue(.{ .color = types.argb(0x61AFEF) }).?);
    try testing.expectEqual(types.argb(0xFF_112233), color.colorFromValue(.{ .string = "112233" }).?);
    try testing.expectEqual(types.argb(0xFF_61AFEF), color.colorFromValue(.{ .string = "#61AFEF" }).?);
}

test "mergeDocumentsInto: later document wins for scalars" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var base = try parser.parse(a, "theme = \"dark\"\n[bar]\nheight = 24\n", "<test>");
    var overlay = try parser.parse(a, "theme = \"light\"\n[bar]\nheight = 32\n", "<test>");

    try parser.mergeDocumentsInto(a, &base, &overlay);

    try testing.expectEqualStrings("light", parse_value.asScalar(base.root.get("theme").?, []const u8).?);
    const bar = base.sections.getPtr("bar").?;
    try testing.expectEqual(@as(i64, 32), parse_value.asScalar(bar.get("height").?, i64).?);
}

test "malformed lines are skipped without aborting the parse" {
    // A bad section header and a bad value don't poison the documents; the
    // parser recovers by skipping to the next line.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\[broken header
        \\good = "value"
        \\[sane]
        \\kept = 7
    );

    try testing.expectEqualStrings("value", parse_value.asScalar(doc.root.get("good").?, []const u8).?);
    const sane = doc.sections.getPtr("sane").?;
    try testing.expectEqual(@as(i64, 7), parse_value.asScalar(sane.get("kept").?, i64).?);
    // C1: skipped lines flag the Document so the load can fail on broken configs.
    try testing.expect(doc.had_errors);
}

test "duplicate key accumulates and flags scalar-duplicate reads" {
    // C14: a genuine repeated declaration reads as an array; a scalar read
    // resolves to the last declaration and calls it out (warn-level).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try parse(a,
        \\[demo]
        \\count = 3
        \\count = 5
    );

    const sec = doc.sections.getPtr("demo").?;
    const val = sec.get("count").?;
    try testing.expectEqual(@as(usize, 2), val.asArray().?.len);
    try testing.expectEqual(@as(i64, 5), parse_value.getAs(sec, i64, "count").?);
}

test "array-of-tables and empty section headers are skipped with a flag" {
    // `[[..]]` is deliberately unsupported; `[]` is an empty name. Both must
    // be warn-and-skipped (not fatal) but flag the Document (C1) so a load
    // refuses to proceed on a partial config.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\[[tiling.arr]]
        \\[bar]
        \\height = 24
        \\[]
        \\width = 10
    );

    try testing.expect(doc.had_errors);
    // The valid sections still parsed; the broken headers did not create keys.
    const bar = doc.sections.getPtr("bar").?;
    try testing.expectEqual(@as(i64, 24), parse_value.asScalar(bar.get("height").?, i64).?);
    try testing.expect(doc.sections.getPtr("tiling.arr") == null);
    try testing.expect(doc.sections.getPtr("") == null);
    try testing.expect(doc.root.get("width") == null);
}

test "unterminated string and junk after a pair are skipped with a flag" {
    // A newline inside a double-quoted string and trailing garbage after a
    // completed pair are both recoverable skips; the surrounding lines parse.
    // (Space-separated bare values accumulate into an array instead of
    // tripping the junk path, so the junk case uses a second string.)
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\a = "unterminated
        \\b = "ok" "junk"
        \\c = 3
    );

    try testing.expect(doc.had_errors);
    try testing.expectEqual(@as(i64, 3), parse_value.asScalar(doc.root.get("c").?, i64).?);
    // `b`'s value was parsed, then the junk flagged the line: b survives.
    try testing.expectEqualStrings("ok", parse_value.asScalar(doc.root.get("b").?, []const u8).?);
    try testing.expect(doc.root.get("a") == null);
}

test "empty key and bare-key flag semantics" {
    // `= value` has no key (InvalidSyntax skip); a bare `flag` parses as a
    // boolean true with no '=' (the TOML-subset's presence flag).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\= 5
        \\flag
        \\present = 1
    );

    try testing.expect(doc.had_errors);
    try testing.expect(parse_value.asScalar(doc.root.get("flag").?, bool).?);
    try testing.expectEqual(@as(i64, 1), parse_value.asScalar(doc.root.get("present").?, i64).?);
}

test "single-quoted and double-quoted strings both terminate correctly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(), "s = 'hello'\n" ++ "d = \"hi\"\n");
    try testing.expect(!doc.had_errors);
    try testing.expectEqualStrings("hello", parse_value.asScalar(doc.root.get("s").?, []const u8).?);
    try testing.expectEqualStrings("hi", parse_value.asScalar(doc.root.get("d").?, []const u8).?);
}

test "mergeDocumentsInto propagates had_errors from an overlay" {
    // C1: a broken overlay flags the merged result even if the base is clean,
    // so a load composing documents can see any source's errors.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var base = try parser.parse(a, "theme = \"dark\"\n", "<test>");
    var broken = try parser.parse(a, "[oops\nstill = \"here\"\n", "<test>");

    try testing.expect(!base.had_errors);
    try testing.expect(broken.had_errors);
    try parser.mergeDocumentsInto(a, &base, &broken);
    try testing.expect(base.had_errors);
    // The valid line in the broken overlay still landed.
    try testing.expectEqualStrings("here", parse_value.asScalar(base.root.get("still").?, []const u8).?);
}

test "color-mix weight markers: isWeightToken / weightFromToken" {
    try testing.expect(parser.isWeightToken("+(weight:50%)"));
    try testing.expect(parser.isWeightToken("(weight:50%)"));
    try testing.expect(parser.isWeightToken("(weight:50)"));
    try testing.expect(!parser.isWeightToken("+"));
    try testing.expect(!parser.isWeightToken("(weight:)"));
    try testing.expect(!parser.isWeightToken("(weight:abc%)"));
    try testing.expect(!parser.isWeightToken("50%"));
    try testing.expect(!parser.isWeightToken("primary_color"));

    try testing.expectEqual(@as(?u32, 50), parser.weightFromToken("+(weight:50%)"));
    try testing.expectEqual(@as(?u32, 25), parser.weightFromToken("(weight:25)"));
    try testing.expectEqual(@as(?u32, null), parser.weightFromToken("+"));
    try testing.expectEqual(@as(?u32, null), parser.weightFromToken("50%"));
}

test "color-mix: a weight token survives the tokenizer instead of erroring" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\[bar]
        \\border_focused = primary_color +(weight:50%) secondary_color
    );
    try testing.expect(!doc.had_errors);
    const bar = doc.sections.getPtr("bar").?;
    const vals = bar.get("border_focused").?.asArray().?;
    // "+(weight:50%)" is one bare token (no space after '+'), so three
    // elements, not four.
    try testing.expectEqual(@as(usize, 3), vals.len);
    try testing.expectEqualStrings("primary_color", parse_value.asScalar(vals[0], []const u8).?);
    try testing.expectEqualStrings("+(weight:50%)", parse_value.asScalar(vals[1], []const u8).?);
    try testing.expectEqualStrings("secondary_color", parse_value.asScalar(vals[2], []const u8).?);
}

test "color-mix: resolveColorExpr averages channels across spellings and weights" {
    // pa = (160, 0, 0), pb = (128, 32, 0); every assertion below is exact.
    // (Names deliberately avoid [0-9a-f] so they can't be misread as hex
    // literals by colorFromValue before the palette lookup.)
    var palette = std.StringHashMap(types.Color).init(testing.allocator);
    defer palette.deinit();
    try palette.put("pa", types.argb(0xA00000));
    try palette.put("pb", types.argb(0x802000));

    // Plain midpoint (unspaced string spelling).
    try testing.expectEqual(types.argb(0x901000), color.resolveColorExpr(.{ .string = "pa+pb" }, &palette).?);
    // Spaced array spelling with a weight on the second operand: b = 25%.
    var spaced = try std.ArrayList(parser.Value).initCapacity(testing.allocator, 4);
    defer spaced.deinit(testing.allocator);
    try spaced.append(testing.allocator, .{ .string = "pa" });
    try spaced.append(testing.allocator, .{ .string = "+" });
    try spaced.append(testing.allocator, .{ .string = "(weight:25%)" });
    try spaced.append(testing.allocator, .{ .string = "pb" });
    try testing.expectEqual(types.argb(0x980800), color.resolveColorExpr(.{ .array = .{ .list = spaced } }, &palette).?);

    // Combined "+(weight:N%)" token (no space after the plus) is equivalent.
    var compact = try std.ArrayList(parser.Value).initCapacity(testing.allocator, 3);
    defer compact.deinit(testing.allocator);
    try compact.append(testing.allocator, .{ .string = "pa" });
    try compact.append(testing.allocator, .{ .string = "+(weight:25%)" });
    try compact.append(testing.allocator, .{ .string = "pb" });
    try testing.expectEqual(types.argb(0x980800), color.resolveColorExpr(.{ .array = .{ .list = compact } }, &palette).?);
    // Reversed weight: b = 75%.
    try testing.expectEqual(types.argb(0x881800), color.resolveColorExpr(.{ .string = "pa+(weight:75%)pb" }, &palette).?);

    // A chain: a stays the head, later operands take their annotation
    // (a=50%, b=25%, a=25%).
    try testing.expectEqual(types.argb(0x980800), color.resolveColorExpr(.{ .string = "pa+(weight:25%)pb+(weight:25%)pa" }, &palette).?);

    // Equal weights beyond two operands share evenly (a=160/0/0,
    // b=128/32/0: r=(160+128+128)/3=139, g=(32+32)/3=21).
    try testing.expectEqual(types.argb(0x8B1500), color.resolveColorExpr(.{ .string = "pa+pb+pb" }, &palette).?);
}

test "color-mix: malformed expressions resolve to null, not garbage" {
    var palette = std.StringHashMap(types.Color).init(testing.allocator);
    defer palette.deinit();
    try palette.put("a", types.argb(0xA00000));
    try palette.put("b", types.argb(0x802000));

    // No '+': not a mix (plain aliases live in getColorFromValue).
    try testing.expect(color.resolveColorExpr(.{ .string = "pa" }, &palette) == null);
    // A weight above 100 is invalid.
    try testing.expect(color.resolveColorExpr(.{ .string = "pa+(weight:150%)pb" }, &palette) == null);
    // An unknown operand is invalid.
    try testing.expect(color.resolveColorExpr(.{ .string = "pa+nope" }, &palette) == null);
    // Stray structure in the array spelling.
    const cases = [_][]const parser.Value{ &.{ .{ .string = "+" }, .{ .string = "pa" }, .{ .string = "pb" } }, &.{ .{ .string = "pa" }, .{ .string = "+" } }, &.{ .{ .string = "pa" }, .{ .string = "+" }, .{ .string = "pb" }, .{ .string = "c" } } };
    for (cases) |cs| {
        var arr = try std.ArrayList(parser.Value).initCapacity(testing.allocator, cs.len);
        defer arr.deinit(testing.allocator);
        try arr.appendSlice(testing.allocator, cs);
        try testing.expect(color.resolveColorExpr(.{ .array = .{ .list = arr } }, &palette) == null);
    }
    // The head operand may never carry a weight.
    try testing.expect(color.resolveColorExpr(.{ .string = "(weight:50%)pa+pb" }, &palette) == null);
}

test "color-mix: a bare operand list mixes equally" {
    var palette = std.StringHashMap(types.Color).init(testing.allocator);
    defer palette.deinit();
    try palette.put("pa", types.argb(0xA00000));
    try palette.put("pb", types.argb(0x802000));

    // `[pa, pb]` with no operator or weights is a 50/50 equal-weight mix.
    var arr = try std.ArrayList(parser.Value).initCapacity(testing.allocator, 2);
    defer arr.deinit(testing.allocator);
    try arr.appendSlice(testing.allocator, &.{ .{ .string = "pa" }, .{ .string = "pb" } });
    const mixed = color.resolveColorExpr(.{ .array = .{ .list = arr } }, &palette) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(types.argb(0x901000), mixed);
    // A single-element list is not a mix; the alias fallback handles it.
    var one = try std.ArrayList(parser.Value).initCapacity(testing.allocator, 1);
    defer one.deinit(testing.allocator);
    try one.append(testing.allocator, .{ .string = "pa" });
    try testing.expect(color.resolveColorExpr(.{ .array = .{ .list = one } }, &palette) == null);
}

test "collectPalette: aliases and + mixes resolve through a fixpoint" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\[bar]
        \\secondary_color   = text_color        # alias of another palette var
        \\primary_color     = secondary_color + text_color
        \\alternative_color = "#000000"
        \\text_color        = "#ffffff"
    );
    color.collectPalette(&doc);
    try testing.expectEqual(types.argb(0xFF_FFFFFF), doc.palette.get("primary_color").?);
    try testing.expectEqual(types.argb(0xFF_FFFFFF), doc.palette.get("secondary_color").?);
    try testing.expectEqual(types.argb(0xFF_000000), doc.palette.get("alternative_color").?);
    try testing.expectEqual(types.argb(0xFF_FFFFFF), doc.palette.get("text_color").?);
}

test "collectPalette: a cyclic mix is skipped, not infinite-looped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\[bar]
        \\primary_color   = secondary_color    # mutual alias (cycle)
        \\secondary_color = primary_color
        \\text_color      = "#ffffff"
    );
    color.collectPalette(&doc);
    try testing.expect(doc.palette.contains("text_color"));
    try testing.expect(!doc.palette.contains("primary_color"));
    try testing.expect(!doc.palette.contains("secondary_color"));
}

test "color-mix: literal arrays parse with accumulated=false, mixing stays intact" {
    // C-16: parsing is orthogonal to the mix half. A genuine single-declaration
    // literal array from any working spelling (bracket or bare, `0x` colors)
    // must keep `accumulated` false so `colorFromValue`/`resolveColorExpr`
    // treat it as a mix unit and never descend as a scalar.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc0 = try parse(arena.allocator(),
        \\[tiling]
        \\x = [1, 2]
    );
    const x = doc0.sections.getPtr("tiling").?.get("x").?;
    try testing.expect(x == .array);
    try testing.expect(!x.array.accumulated);
    try testing.expectEqual(@as(usize, 2), x.array.list.items.len);
    var doc5 = try parse(arena.allocator(),
        \\icons = 0xac3232, 0x52263e
    );
    const icons = doc5.root.get("icons").?;
    try testing.expect(icons == .array);
    try testing.expect(!icons.array.accumulated);
    try testing.expectEqual(@as(usize, 2), icons.array.list.items.len);
    var doc6 = try parse(arena.allocator(),
        \\x = [0xac3232, 0x52263e]
    );
    const x6 = doc6.root.get("x").?;
    try testing.expect(x6 == .array);
    try testing.expect(!x6.array.accumulated);
}

// The three header-contract rejection guards. Each construct
// must flag had_errors, drop its line, and report file:line:col through the
// diagnostics bag (the runner's logFn captures warn lines there).
test "rejects inline tables, dotted keys, and date-shaped bare tokens" {
    const diagnostics = @import("diagnostics");
    var diag: diagnostics.Diagnostics = .{ .allocator = testing.allocator };
    defer diag.deinit();
    diagnostics.diagnostics = &diag;
    defer diagnostics.diagnostics = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // Inline table at the value head: rejected (was silently a string array).
    var doc = try parse(arena.allocator(), "x = { a = 1 }\n");
    try testing.expect(doc.had_errors);
    try testing.expect(doc.root.get("x") == null);

    // Dotted key: rejected (dotted names exist only as section headers).
    doc = try parse(arena.allocator(), "a.b = 1\n");
    try testing.expect(doc.had_errors);
    try testing.expect(doc.root.get("a.b") == null);
    try testing.expect(doc.root.get("a") == null);

    // Date-shaped bare token: rejected (no date type; string fallback
    // would swallow it silently).
    doc = try parse(arena.allocator(), "d = 2024-01-01\n");
    try testing.expect(doc.had_errors);
    try testing.expect(doc.root.get("d") == null);

    // Syntax-tier messages, each carrying file:line:col ("<test>:1:").
    try testing.expectEqual(@as(usize, 3), diag.count());
    const needles = [_][]const u8{
        "invalid value for key 'x'", // inline table -> InvalidValue
        "InvalidSyntax", // dotted key
        "invalid value for key 'd'", // date -> InvalidValue
    };
    for (needles) |needle| {
        var found = false;
        for (diag.items.items) |d| {
            if (std.mem.indexOf(u8, d.message, needle) != null) found = true;
        }
        try testing.expect(found);
    }
    for (diag.items.items) |d| {
        try testing.expect(std.mem.indexOf(u8, d.message, "<test>:1:") != null);
    }
}

// Array grammar: commas are optional separators, trailing commas are allowed,
// nested arrays and comments/newlines inside a list are accepted.
test "array grammar: optional commas, trailing comma, nesting, comments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\plain = [1 2 3]
        \\trailing = [1, 2, 3,]
        \\nested = [[1, 2], [3, [4]]]
        \\spaced = [
        \\  1, # first
        \\  2
        \\]
    );

    try testing.expect(!doc.had_errors);
    const plain = doc.root.get("plain").?.asArray().?;
    try testing.expectEqual(@as(usize, 3), plain.len);
    try testing.expectEqual(@as(i64, 1), parse_value.asScalar(plain[0], i64).?);
    try testing.expectEqual(@as(i64, 3), parse_value.asScalar(plain[2], i64).?);

    const trailing = doc.root.get("trailing").?.asArray().?;
    try testing.expectEqual(@as(usize, 3), trailing.len);

    const nested = doc.root.get("nested").?.asArray().?;
    try testing.expectEqual(@as(usize, 2), nested.len);
    const inner = nested[1].asArray().?;
    try testing.expectEqual(@as(usize, 2), inner.len);
    try testing.expectEqual(@as(usize, 1), inner[1].asArray().?.len);
    try testing.expectEqual(@as(i64, 4), parse_value.asScalar(inner[1].asArray().?[0], i64).?);

    const spaced = doc.root.get("spaced").?.asArray().?;
    try testing.expectEqual(@as(usize, 2), spaced.len);
    try testing.expectEqual(@as(i64, 2), parse_value.asScalar(spaced[1], i64).?);
}

test "duplicate arrays accumulate flat; scalar reads still use the last item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parse(arena.allocator(),
        \\[demo]
        \\list = [1, 2]
        \\list = [3, 4]
    );
    const sec = doc.sections.getPtr("demo").?;
    const val = sec.get("list").?;
    const items = val.asArray().?;
    try testing.expectEqual(@as(usize, 4), items.len);
    try testing.expectEqual(@as(i64, 4), parse_value.getAs(sec, i64, "list").?);
}

test "malformed arrays flag the document and leave the key absent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // A bad value inside a list drops the line but recovers on the next one.
    var doc = try parse(arena.allocator(),
        \\bad = [1, { a = 1 }]
        \\good = 7
    );
    try testing.expect(doc.had_errors);
    try testing.expect(doc.root.get("bad") == null);
    try testing.expectEqual(@as(i64, 7), parse_value.asScalar(doc.root.get("good").?, i64).?);

    // An unclosed list runs to EOF (lists may span newlines) and is rejected.
    var doc2 = try parse(arena.allocator(), "unclosed = [1, [2, 3]\n");
    try testing.expect(doc2.had_errors);
    try testing.expect(doc2.root.get("unclosed") == null);
}

test "getAsOrWarn reads one entry, marks it consumed, and warns once" {
    const diagnostics = @import("diagnostics");
    var diag: diagnostics.Diagnostics = .{ .allocator = testing.allocator };
    defer diag.deinit();
    diagnostics.diagnostics = &diag;
    defer diagnostics.diagnostics = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try parser.parse(arena.allocator(), "[demo]\nheight = true\n", "<demo.toml>");
    const sec = doc.sections.getPtr("demo").?;

    try testing.expect(parse_value.getAsOrWarn(sec, i64, "height") == null);
    try testing.expect(sec.entries.items[0].consumed);
    try testing.expectEqual(@as(usize, 1), diag.count());
    try testing.expect(diag.contains("expects a number, got a boolean (<demo.toml>:2)"));
}

// Section-level entry diagnostics name the entry's FILE, not just its
// line, so a key an include/theme file contributed names THAT file. parse
// labels entries with the parser's source label; the cross-file merge passes
// the origin entry's label through; all three entry diagnostics (wrong type,
// scalar duplicate, unconsumed key) print file:line.
test "entry diagnostics name the source file:line, across merge too" {
    const diagnostics = @import("diagnostics");
    var diag: diagnostics.Diagnostics = .{ .allocator = testing.allocator };
    defer diag.deinit();
    diagnostics.diagnostics = &diag;
    defer diagnostics.diagnostics = null;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var doc = try parser.parse(a,
        \\[bar]
        \\height = true
        \\dup = 1
        \\dup = 2
        \\heigth = 1
    , "<theme.toml>");

    // Structural: every entry recorded its source file; a duplicate keeps
    // the FIRST declaration's line (and file).
    const bar = doc.sections.getPtr("bar").?;
    try testing.expectEqualStrings("<theme.toml>", bar.entries.items[0].file);
    try testing.expectEqual(@as(usize, 3), bar.entries.items[1].line);
    try testing.expectEqualStrings("<theme.toml>", bar.entries.items[1].file);

    // Wrong-typed value -> getAsOrWarn names file:line.
    try testing.expect(parse_value.getAsOrWarn(bar, i64, "height") == null);
    // Scalar read of the accumulated duplicate -> "first at file:line".
    _ = bar.get("dup");
    // The typo'd key nobody consumed -> warnUnconsumed names file:line.
    bar.warnUnconsumed("bar");

    // Exactly the three entry diagnostics: the parse itself is clean.
    try testing.expectEqual(@as(usize, 3), diag.count());
    try testing.expect(diag.contains("(<theme.toml>:2)"));
    try testing.expect(diag.contains("first at <theme.toml>:3"));
    try testing.expect(diag.contains("(<theme.toml>:5)"));

    // Cross-file merge: a key NEW in the overlay carries the overlay's file;
    // a duplicate keeps the first declaration's file (the line the warning
    // would name stays the first file's too).
    var overlay = try parser.parse(a,
        \\[bar]
        \\height = false
        \\extra = 1
    , "<overlay.toml>");
    try parser.mergeDocumentsInto(a, &doc, &overlay);
    const merged_bar = doc.sections.getPtr("bar").?;
    var height_file: ?[]const u8 = null;
    var extra_file: ?[]const u8 = null;
    for (merged_bar.entries.items) |e| {
        if (std.mem.eql(u8, e.key, "height")) height_file = e.file;
        if (std.mem.eql(u8, e.key, "extra")) extra_file = e.file;
    }
    try testing.expectEqualStrings("<theme.toml>", height_file.?);
    try testing.expectEqualStrings("<overlay.toml>", extra_file.?);
}
