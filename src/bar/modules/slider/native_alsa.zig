//! Dependency-free ALSA control backend for the volume segment.

const std = @import("std");
const slider = @import("slider");

const c = @import("c_libc");

pub const SNDRV_CTL_ELEM_IFACE_MIXER = 2;
pub const SNDRV_CTL_ELEM_TYPE_BOOLEAN = 1;
pub const SNDRV_CTL_ELEM_TYPE_INTEGER = 2;
pub const SNDRV_CTL_ELEM_ACCESS_READ: c_uint = 0x0001;
pub const SNDRV_CTL_ELEM_ACCESS_WRITE: c_uint = 0x0002;
pub const SNDRV_CTL_ELEM_ACCESS_INACTIVE: c_uint = 0x0008;

pub const ElemId = extern struct {
    numid: c_uint,
    iface: c_int,
    device: c_uint,
    subdevice: c_uint,
    name: [44]u8,
    index: c_uint,

    pub fn matches(self: *const ElemId, name: []const u8) bool {
        if (self.iface != SNDRV_CTL_ELEM_IFACE_MIXER) return false;
        return std.mem.eql(u8, clipToFirstNul(&self.name), name);
    }
};

pub const ElemList = extern struct { offset: c_uint, space: c_uint, used: c_uint, count: c_uint, pids: ?*ElemId, reserved: [50]u8 };

const InfoInteger = extern struct { min: c_long, max: c_long, step: c_long };

const InfoUnion = extern union {
    integer: InfoInteger,
    integer64: extern struct { min: i64, max: i64, step: i64 },
    enumerated: extern struct { items: c_uint, item: c_uint, name: [64]u8, names_ptr: u64, names_length: c_uint },
    reserved: [128]u8,
};

pub const ElemInfo = extern struct { id: ElemId, type: c_int, access: c_uint, count: c_uint, owner: c_int, value: InfoUnion, reserved: [64]u8 };

const ValueUnion = extern union { integer: [128]c_long, integer64: [64]i64, enumerated: [128]c_uint, bytes: [512]u8 };

pub const ElemValue = extern struct { id: ElemId, indirect: c_uint, value: ValueUnion, reserved: [128]u8 };

fn ioc(comptime dir: u2, comptime nr: u8, comptime T: type) c_ulong {
    return (@as(c_ulong, dir) << 30) | (@as(c_ulong, 'U') << 8) | nr | (@as(c_ulong, @sizeOf(T)) << 16);
}

fn devctl(fd: c_int, request: c_ulong, ptr: anytype) c_int {
    // musl declares the request as `int`, glibc as `unsigned long`: match
    // whichever this libc's header says (bit-31 requests sign-extend on musl).
    const Req = @typeInfo(@TypeOf(c.ioctl)).@"fn".param_types[1].?;
    const req: Req = if (@typeInfo(Req).int.signedness == .signed)
        @bitCast(@as(u32, @truncate(request)))
    else
        request;
    return c.ioctl(fd, req, ptr);
}

pub const CardInfo = extern struct { card: c_int, pad: c_int, id: [16]u8, driver: [16]u8, name: [32]u8, longname: [80]u8, reserved_: [16]u8, mixername: [80]u8, components: [128]u8 };

pub const CARD_INFO = ioc(2, 0x01, CardInfo);

pub fn isShimCard(name: []const u8) bool {
    for ([_][]const u8{ "pipewire", "pulse", "pulseaudio" }) |shim| {
        if (std.ascii.findIgnoreCase(name, shim) != null) return true;
    }
    return false;
}

pub const ELEM_LIST = ioc(3, 0x10, ElemList);
pub const ELEM_INFO = ioc(3, 0x11, ElemInfo);
pub const ELEM_READ = ioc(3, 0x12, ElemValue);
pub const ELEM_WRITE = ioc(3, 0x13, ElemValue);

pub fn rawFromPct(pct: u8, min: c_long, max: c_long) c_long {
    return slider.rawFromPct(c_long, pct, min, max);
}

pub fn pctFromRaw(raw: c_long, min: c_long, max: c_long) u8 {
    return slider.pctFromRaw(c_long, raw, min, max);
}

pub const max_channels: u32 = 128;

pub fn validChannelCount(count: u32) bool {
    return count > 0 and count <= max_channels;
}

fn readElem(fd: c_int, numid: c_uint, out: []c_long) bool {
    var v = std.mem.zeroes(ElemValue);
    v.id.numid = numid;
    if (devctl(fd, ELEM_READ, &v) != 0) return false;
    @memcpy(out, v.value.integer[0..@min(out.len, v.value.integer.len)]);
    return true;
}

pub fn fillChannels(out: []c_long, count: usize, value: c_long) []c_long {
    const n = @min(count, out.len);
    @memset(out[0..n], value);
    return out[0..n];
}

pub fn anyChannelMuted(values: []const c_long) bool {
    for (values) |v| if (v == 0) return true;
    return false;
}

fn writeElem(fd: c_int, numid: c_uint, values: []const c_long) bool {
    var v = std.mem.zeroes(ElemValue);
    v.id.numid = numid;
    const n = @min(values.len, v.value.integer.len);
    @memcpy(v.value.integer[0..n], values[0..n]);
    return devctl(fd, ELEM_WRITE, &v) == 0;
}

fn elemInfo(fd: c_int, id: ElemId) ?ElemInfo {
    var info = std.mem.zeroes(ElemInfo);
    info.id = id;
    if (devctl(fd, ELEM_INFO, &info) != 0) return null;
    return info;
}

pub const Master = struct {
    fd: c_int,
    numid: c_uint,
    count: u32,
    min: c_long,
    max: c_long,
    switch_numid: c_uint,
    switch_count: u32,

    pub fn close(self: *const Master) void {
        _ = c.close(self.fd);
    }

    pub fn setVolumePct(self: *const Master, pct: u8) bool {
        if (!validChannelCount(self.count)) return false;
        const target = rawFromPct(slider.clampPct(pct), self.min, self.max);
        var values: [max_channels]c_long = undefined;
        return writeElem(self.fd, self.numid, fillChannels(&values, @as(usize, self.count), target));
    }

    pub fn readVolumePct(self: *const Master) ?u8 {
        if (!validChannelCount(self.count)) return null;
        var values: [max_channels]c_long = undefined;
        if (!readElem(self.fd, self.numid, &values)) return null;
        return pctFromRaw(values[0], self.min, self.max);
    }

    pub fn readMuted(self: *const Master) ?bool {
        if (self.switch_numid == 0 or !validChannelCount(self.switch_count)) return null;
        var values: [max_channels]c_long = undefined;
        if (!readElem(self.fd, self.switch_numid, &values)) return null;
        const n: usize = @min(@as(usize, self.switch_count), values.len);
        return anyChannelMuted(values[0..n]);
    }

    pub fn setMuted(self: *const Master, muted: bool) bool {
        if (self.switch_numid == 0 or !validChannelCount(self.switch_count)) return false;
        const v: c_long = if (muted) 0 else 1;
        var values: [max_channels]c_long = undefined;
        return writeElem(self.fd, self.switch_numid, fillChannels(&values, @as(usize, self.switch_count), v));
    }
};

const max_elem_scan: usize = 512;

fn cardName(fd: c_int) ?[]const u8 {
    var info: CardInfo = std.mem.zeroes(CardInfo);
    if (devctl(fd, CARD_INFO, &info) != 0) return null;
    const name = info.name[0..];
    return clipToFirstNul(name);
}

pub fn clipToFirstNul(buf: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

fn cardIsShim(fd: c_int) bool {
    const name = cardName(fd) orelse return false;
    return isShimCard(name);
}

pub fn usable(info: ElemInfo, typ: c_int) bool {
    return info.type == typ and (info.access & SNDRV_CTL_ELEM_ACCESS_READ) != 0 and (info.access & SNDRV_CTL_ELEM_ACCESS_WRITE) != 0 and (info.access & SNDRV_CTL_ELEM_ACCESS_INACTIVE) == 0;
}

pub fn find(elems: []const ElemId, name: []const u8) ?ElemId {
    for (elems) |id| if (id.matches(name)) return id;
    return null;
}

fn masterOn(fd: c_int) ?Master {
    if (cardIsShim(fd)) return null;

    var ids: [max_elem_scan]ElemId = undefined;
    var list = std.mem.zeroes(ElemList);
    if (devctl(fd, ELEM_LIST, &list) != 0 or list.count == 0 or list.count > max_elem_scan) return null;
    list.space = list.count;
    list.pids = @ptrCast(&ids);
    if (devctl(fd, ELEM_LIST, &list) != 0) return null;
    const elems = ids[0..@min(list.used, list.count)];

    const vol = find(elems, "Master Playback Volume") orelse find(elems, "Master") orelse return null;
    const vi = elemInfo(fd, vol) orelse return null;
    if (!usable(vi, SNDRV_CTL_ELEM_TYPE_INTEGER) or !validChannelCount(vi.count)) return null;

    var switch_numid: c_uint = 0;
    var switch_count: u32 = 0;
    if (find(elems, "Master Playback Switch")) |sw| {
        if (elemInfo(fd, sw)) |si| {
            if (usable(si, SNDRV_CTL_ELEM_TYPE_BOOLEAN) and validChannelCount(si.count)) {
                switch_numid = si.id.numid;
                switch_count = si.count;
            }
        }
    }
    return .{ .fd = fd, .numid = vi.id.numid, .count = vi.count, .min = vi.value.integer.min, .max = vi.value.integer.max, .switch_numid = switch_numid, .switch_count = switch_count };
}

pub fn openMaster() ?Master {
    var path: [32]u8 = undefined;
    for (0..32) |card| {
        const p = std.fmt.bufPrintSentinel(&path, "/dev/snd/controlC{d}", .{card}, 0) catch return null;
        const fd = c.open(p, c.O_RDWR | c.O_CLOEXEC, @as(c_uint, 0));
        if (fd < 0) continue;
        if (masterOn(fd)) |m| return m;
        _ = c.close(fd);
    }
    return null;
}
