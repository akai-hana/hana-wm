//! Diagnostic capture for `--check-config` and tests.

const std = @import("std");

pub const Diagnostic = struct {
    level: std.log.Level,
    module: []const u8,
    message: []const u8,
};

pub const Diagnostics = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Diagnostic) = .empty,

    pub fn deinit(self: *Diagnostics) void {
        for (self.items.items) |d| {
            self.allocator.free(d.module);
            self.allocator.free(d.message);
        }
        self.items.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Diagnostics) usize {
        return self.items.items.len;
    }

    pub fn contains(self: *const Diagnostics, needle: []const u8) bool {
        for (self.items.items) |d| {
            if (std.mem.indexOf(u8, d.message, needle) != null) return true;
        }
        return false;
    }

    pub const Line = struct {
        text: []const u8,
        truncated: bool,
    };

    pub fn line(d: Diagnostic, buf: []u8) Line {
        if (std.fmt.bufPrint(buf, "[{s}] {s}", .{ d.module, d.message })) |text| {
            return .{ .text = text, .truncated = false };
        } else |_| {
            const pieces = [_][]const u8{ "[", d.module, "] ", d.message };
            var pos: usize = 0;
            for (pieces) |piece| {
                const n = @min(buf.len - pos, piece.len);
                @memcpy(buf[pos..][0..n], piece[0..n]);
                pos += n;
            }
            return .{ .text = buf[0..pos], .truncated = true };
        }
    }
};

pub var diagnostics: ?*Diagnostics = null;

pub fn capture(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const c = diagnostics orelse return;
    if (level != .warn and level != .err) return;
    const message = std.fmt.allocPrint(c.allocator, format, args) catch {
        const module = c.allocator.dupe(u8, "diagnostics") catch return;
        const fallback = c.allocator.dupe(u8, "(diagnostic text could not be allocated)") catch {
            c.allocator.free(module);
            return;
        };
        c.items.append(c.allocator, .{ .level = level, .module = module, .message = fallback }) catch {
            c.allocator.free(module);
            c.allocator.free(fallback);
        };
        return;
    };
    const tag = c.allocator.dupe(u8, @tagName(scope)) catch {
        c.allocator.free(message);
        return;
    };
    c.items.append(c.allocator, .{ .level = level, .module = tag, .message = message }) catch {
        c.allocator.free(message);
        c.allocator.free(tag);
    };
}
