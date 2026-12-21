//! Floating config fragment: the [drag] subtree and its knob table.

const std = @import("std");
const parser = @import("parser");
const types = @import("types");
const knob = @import("knob");

pub const Config = struct {
    snap_distance: types.ScalableValue = types.ScalableValue.absolute(8.0),

    pub fn deinit(_: *Config, _: std.mem.Allocator) void {}
};

pub const knobs = [_]knob.Knob{
    knob.knob(&.{knob.place(types.section_drag, "snap_distance")}, "snap_distance", .{ .scalable = 0.0 }),
};

comptime {
    knob.validateTable(Config, &knobs, &.{});
}

pub const sections = &[_][]const u8{types.section_drag};
pub const fallback_sections = &[_][]const u8{"drag"};

pub fn parse(allocator: std.mem.Allocator, doc: *parser.Document) !Config {
    var cfg: Config = .{};
    errdefer cfg.deinit(allocator);
    try knob.applyAll(Config, doc, allocator, &cfg, &knobs);
    return cfg;
}

pub fn validate(_: *const Config) !void {}
