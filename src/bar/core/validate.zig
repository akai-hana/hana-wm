//! Bar config validation against the compiled segment registry.
//!
//! `bar.config` parses layout columns without knowing which segments exist.
//! This module owns the lookup into the generated bar module registry and
//! rejects unknown or overlay-only segment names with source diagnostics.

const std = @import("std");
const log = std.log.scoped(.bar_config);
const build_options = @import("build_options");
const parser = @import("parser");
const parse_value = @import("value");
const types = @import("types");
const config_types = @import("bar.config_types");
const segmod = @import("segment");

/// Validate every `[bar.layout.<anchor>]` column in `doc` when `[bar]` is
/// present. The embedded fallback is exempt so its boot floor can never be
/// rejected by a modular build.
pub fn validateDocument(doc: *parser.Document) error{InvalidConfig}!void {
    if (doc.getSection(types.section_bar) == null) return;
    var section_buf: [types.section_prefix_bar_layout.len + max_anchor_name_len]u8 = undefined;
    for (config_types.layout_anchors) |anchor| {
        // The buffer is sized from the longest anchor name above, so overflow
        // cannot occur; treat it as an invalid config rather than panicking.
        const section_name = std.fmt.bufPrint(&section_buf, "{s}{s}", .{ types.section_prefix_bar_layout, anchor.name }) catch return error.InvalidConfig;
        const layout_section = doc.getSection(section_name) orelse continue;
        const seg_arr = parse_value.getAs(layout_section, []const parser.Value, "segments") orelse continue;
        try rejectUnknownSegments(layout_section, anchor.name, seg_arr);
    }
}

const max_anchor_name_len = blk: {
    var longest: usize = 0;
    for (config_types.layout_anchors) |anchor| longest = @max(longest, anchor.name.len);
    break :blk longest;
};

fn segmentsSource(section: *parser.Section) struct { file: []const u8, line: usize } {
    for (section.entries.items) |entry| if (std.mem.eql(u8, entry.key, "segments"))
        return .{ .file = if (entry.file.len == 0) "<input>" else entry.file, .line = entry.line };
    return .{ .file = "<input>", .line = 0 };
}

fn rejectUnknownSegments(section: *parser.Section, anchor: []const u8, seg_arr: []const parser.Value) error{InvalidConfig}!void {
    if (comptime !build_options.has_bar) return;
    if (comptime !segmod.hasRegisteredSegments()) return;
    const src = segmentsSource(section);
    // The embedded fallback must never reject its own boot floor.
    if (std.mem.eql(u8, src.file, types.embedded_fallback_label)) return;
    var bad = false;
    for (seg_arr) |val| {
        const name = parse_value.asScalar(val, []const u8) orelse continue;
        const id = segmod.segId(name) orelse {
            log.err("Bar: segment '{s}' in [bar.layout.{s}] is not registered in this build ({s}:{d}); rejecting the config (check the spelling, or whether this build includes the segment's module)", .{ name, anchor, src.file, src.line });
            bad = true;
            continue;
        };
        if (segmod.segmentAt(id).overlay != null) {
            log.err("Bar: segment '{s}' in [bar.layout.{s}] is an overlay-only provider and has no measurable layout slot " ++
                "({s}:{d}); rejecting the config (it activates as a runtime overlay on its host segment)", .{ name, anchor, src.file, src.line });
            bad = true;
        }
    }
    if (bad) return error.InvalidConfig;
}
