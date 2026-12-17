//! Headless tests for the shared contract dispatch primitives
//! (`providerOf` first-match lookup and `callAll` fan-out).

const std = @import("std");
const testing = std.testing;
const dispatch = @import("contract_dispatch");

const Ctx = struct {
    seen: [4]u8 = undefined,
    len: usize = 0,

    fn record(self: *Ctx, tag: u8) void {
        self.seen[self.len] = tag;
        self.len += 1;
    }
};

const Module = struct {
    tag: u8,
    hook: ?*const fn (*Ctx) void = null,
    other: ?*const fn (*Ctx) void = null,
};

fn hookTag(comptime tag: u8) *const fn (*Ctx) void {
    return struct {
        fn call(ctx: *Ctx) void {
            ctx.record(tag);
        }
    }.call;
}

test "providerOf returns the first binder pointer and null when absent" {
    const modules = [_]Module{
        .{ .tag = 1, .other = hookTag(10) },
        .{ .tag = 2, .hook = hookTag(20) },
        .{ .tag = 3, .hook = hookTag(30) },
    };
    const found = dispatch.providerOf(Module, &modules, .hook).?;
    try testing.expectEqual(@as(*const Module, &modules[1]), found);
    try testing.expect(found.tag == 2);
    try testing.expect(dispatch.providerOf(Module, &modules, .other).?.tag == 1);
    try testing.expect(dispatch.providerOf(Module, &.{}, .hook) == null);
}

test "callAll fans out to bound hooks only, in registry order" {
    const modules = [_]Module{
        .{ .tag = 1 },
        .{ .tag = 2, .hook = hookTag(20), .other = hookTag(21) },
        .{ .tag = 3, .hook = hookTag(30) },
        .{ .tag = 4, .other = hookTag(41) },
    };
    var ctx: Ctx = .{};
    dispatch.callAll(Module, &modules, .hook, .{&ctx});
    try testing.expectEqual(@as(usize, 2), ctx.len);
    try testing.expectEqualSlices(u8, &.{ 20, 30 }, ctx.seen[0..ctx.len]);

    var other_ctx: Ctx = .{};
    dispatch.callAll(Module, &modules, .other, .{&other_ctx});
    try testing.expectEqual(@as(usize, 2), other_ctx.len);
    try testing.expectEqualSlices(u8, &.{ 21, 41 }, other_ctx.seen[0..other_ctx.len]);
}
