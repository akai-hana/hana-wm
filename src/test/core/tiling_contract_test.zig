//! Acceptance for the registry helpers: `moduleOfRegistry` can inject a fake
//! layout registry instead of depending on the generated singleton.

// build-gate: tiling

const std = @import("std");
const testing = std.testing;
const contract = @import("tiling.contract");

fn fakeCompute(_: *const contract.View, out: *contract.List) void {
    _ = out;
}

test "moduleOfRegistry injects a one-layout registry; out-of-range is null" {
    const fake: [1]contract.Layout = .{
        .{ .name = "only", .compute = fakeCompute, .variant_count = 1 },
    };
    const got = contract.moduleOfRegistry(&fake, 0);
    try testing.expect(got != null);
    try testing.expectEqualStrings("only", got.?.name);
    try testing.expect(contract.moduleOfRegistry(&fake, 1) == null);
    try testing.expect(contract.moduleOfRegistry(&fake, 255) == null);
    try testing.expect(contract.moduleOfRegistry(&[_]contract.Layout{}, 0) == null);
}
