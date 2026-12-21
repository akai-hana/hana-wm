//! Always-present core config fragment.

const std = @import("std");
const parser = @import("parser");
const types = @import("types");
const knob = @import("knob");
const binds = @import("binds");

pub const knobs = [_]knob.Knob{
    knob.knob(&.{knob.place(types.section_display, "dpi")}, "dpi", .{ .opt_float = .{ .min = 20.0, .max = 1000.0 } }),
    knob.knob(&.{knob.place(types.section_core, "key_repeat")}, "key_repeat", .b),
};

comptime {
    knob.validateTable(types.CoreConfig, &knobs, &.{});
}

pub const sections = &[_][]const u8{
    types.section_binds,      types.section_binds_alt,
    types.section_display,    types.section_core,
    types.section_fullscreen,
};

pub const accumulate_exempt = &[_]types.SectionKey{
    .{ .section = types.section_binds },
};

pub fn parse(allocator: std.mem.Allocator, doc: *parser.Document) !types.CoreConfig {
    var core: types.CoreConfig = .{};
    errdefer core.deinit(allocator);
    try binds.parseKeybindings(allocator, doc, &core);
    try knob.applyAll(types.CoreConfig, doc, allocator, &core, &knobs);
    return core;
}

pub fn validate(_: *const types.CoreConfig) !void {}
