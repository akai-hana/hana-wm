//! Test module for the dependency-free ALSA control backend.
//!
//! The pure ABI-size/ioctl-encoding/percent-mapping logic lives HERE, not in
//! native_alsa.zig: an inline test in an imported module is never analyzed by
//! this harness. The suite pins the ABI layouts, the ioctl encodings, and the
//! percent mapping's inverted-range guard.
//!
//! The live ioctl read/write path is verified against the probing machine's
//! card (see the module doc) and cannot run in unit tests.

const std = @import("std");
const native_alsa = @import("bar.native_alsa");

test "UAPI element struct sizes are the pinned ABI" {
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(native_alsa.ElemId));
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(native_alsa.ElemList));
    try std.testing.expectEqual(@as(usize, 272), @sizeOf(native_alsa.ElemInfo));
    try std.testing.expectEqual(@as(usize, 1224), @sizeOf(native_alsa.ElemValue));
}

test "control ioctls encode the UAPI numbers" {
    try std.testing.expectEqual(@as(c_ulong, 0xc0505510), native_alsa.ELEM_LIST);
    try std.testing.expectEqual(@as(c_ulong, 0xc1105511), native_alsa.ELEM_INFO);
    try std.testing.expectEqual(@as(c_ulong, 0xc4c85512), native_alsa.ELEM_READ);
    try std.testing.expectEqual(@as(c_ulong, 0xc4c85513), native_alsa.ELEM_WRITE);
}

test "native_alsa.rawFromPct maps percent linearly onto min..max" {
    // The exact range amixer reports on the probing card (0..87).
    try std.testing.expectEqual(@as(c_long, 44), native_alsa.rawFromPct(50, 0, 87));
    try std.testing.expectEqual(@as(c_long, 0), native_alsa.rawFromPct(0, 0, 87));
    try std.testing.expectEqual(@as(c_long, 87), native_alsa.rawFromPct(100, 0, 87));
    try std.testing.expectEqual(@as(c_long, 5), native_alsa.rawFromPct(1, 0, 500));
    // Softvol-style 0..65536 range.
    try std.testing.expectEqual(@as(c_long, 32768), native_alsa.rawFromPct(50, 0, 65536));
    try std.testing.expectEqual(@as(c_long, 65536), native_alsa.rawFromPct(100, 0, 65536));
}

test "native_alsa.pctFromRaw inverts native_alsa.rawFromPct" {
    // Nearest-rounding is not lossless at odd spans (like amixer's), so the
    // round-trip assertions use spans where the midpoint is exact.
    try std.testing.expectEqual(@as(u8, 50), native_alsa.pctFromRaw(native_alsa.rawFromPct(50, 0, 65536), 0, 65536));
    try std.testing.expectEqual(@as(u8, 100), native_alsa.pctFromRaw(87, 0, 87));
    try std.testing.expectEqual(@as(u8, 0), native_alsa.pctFromRaw(0, 0, 87));
    try std.testing.expectEqual(@as(u8, 51), native_alsa.pctFromRaw(44, 0, 87));
    // Out-of-range raw clamps.
    try std.testing.expectEqual(@as(u8, 100), native_alsa.pctFromRaw(9999, 0, 87));
}

test "native_alsa.pctFromRaw handles a zero or inverted range" {
    try std.testing.expectEqual(@as(u8, 0), native_alsa.pctFromRaw(50, 0, 0));
    try std.testing.expectEqual(@as(u8, 0), native_alsa.pctFromRaw(50, 10, 5));
    try std.testing.expectEqual(@as(c_long, 10), native_alsa.rawFromPct(50, 10, 10));
}

// ---------------------------------------------------------------------------
// Shim-card rejection. A PipeWire- or PulseAudio-exposed ALSA control card
// accepts a write and reports success while the audio the user is hearing does
// not move, so accepting one is worse than failing: the bar would show the
// level it just set. These are name tests, so they need no /dev/snd.

test "real kernel cards are not treated as shims" {
    try std.testing.expect(!native_alsa.isShimCard("HDA Intel PCH"));
    try std.testing.expect(!native_alsa.isShimCard("USB Audio"));
    try std.testing.expect(!native_alsa.isShimCard("Dummy"));
    try std.testing.expect(!native_alsa.isShimCard(" bcm2835 Headphones"));
}

test "pipewire- and pulse-exposed cards are rejected" {
    try std.testing.expect(native_alsa.isShimCard("pipewire"));
    try std.testing.expect(native_alsa.isShimCard("PipeWire"));
    try std.testing.expect(native_alsa.isShimCard("pulse"));
    try std.testing.expect(native_alsa.isShimCard("PulseAudio"));
    try std.testing.expect(native_alsa.isShimCard("pipewire-sink"));
}

test "shim match is case-insensitive and substring-based" {
    try std.testing.expect(native_alsa.isShimCard("PIPEWIRE"));
    try std.testing.expect(native_alsa.isShimCard("pl pipewire card"));
    try std.testing.expect(native_alsa.isShimCard("PipeWire ALSA Sink"));
}

test "card name extraction stops at the NUL and tolerates a full field" {
    // A 32-char name with no terminator must yield all 32 bytes rather than
    // reading past the field, and a short one must not carry trailing zeros.
    // Exercises the same helper cardName calls (native_alsa.clipToFirstNul),
    // not a locally re-derived extraction: a regression in the real one
    // fails here.
    const full: [32]u8 = @splat('a');
    try std.testing.expectEqual(@as(usize, 32), native_alsa.clipToFirstNul(&full).len);

    const padded = [_]u8{ 'H', 'D', 'A', 0, 0, 0 };
    try std.testing.expectEqualStrings("HDA", native_alsa.clipToFirstNul(&padded));
}

test "CardInfo matches the 376-byte UAPI layout and CARD_INFO encoding" {
    try std.testing.expectEqual(@as(usize, 376), @sizeOf(native_alsa.CardInfo));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(native_alsa.CardInfo, "name"));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(@TypeOf(@as(native_alsa.CardInfo, undefined).name)));
    try std.testing.expectEqual(@as(c_ulong, 0x81785501), native_alsa.CARD_INFO);
}

fn elemId(numid: c_uint, name: []const u8) native_alsa.ElemId {
    var id = std.mem.zeroes(native_alsa.ElemId);
    id.numid = numid;
    id.iface = native_alsa.SNDRV_CTL_ELEM_IFACE_MIXER;
    @memcpy(id.name[0..name.len], name);
    return id;
}

test "ElemId.matches compares the complete NUL-clipped name in the MIXER iface" {
    const id = elemId(7, "Master");
    try std.testing.expect(id.matches("Master"));
    try std.testing.expect(!id.matches("Master Playback Switch"));
    try std.testing.expect(!id.matches("Mast"));
    try std.testing.expect(!id.matches("master"));
    var wrong_iface = id;
    wrong_iface.iface = 1;
    try std.testing.expect(!wrong_iface.matches("Master"));
}

test "find skips prefix-lookalikes and picks the exact control in order" {
    const elems = [_]native_alsa.ElemId{
        elemId(1, "Master Playback Switch"),
        elemId(2, "Master Mono Playback Volume"),
        elemId(3, "Master"),
        elemId(4, "Master Playback Volume"),
    };
    try std.testing.expectEqual(@as(c_uint, 4), native_alsa.find(&elems, "Master Playback Volume").?.numid);
    try std.testing.expectEqual(@as(c_uint, 3), native_alsa.find(&elems, "Master").?.numid);
    try std.testing.expectEqual(@as(c_uint, 1), native_alsa.find(&elems, "Master Playback Switch").?.numid);
    try std.testing.expectEqual(@as(?native_alsa.ElemId, null), native_alsa.find(&elems, "Master Mono"));
}

test "usable requires READ, WRITE, active, and the requested element type" {
    var info = std.mem.zeroes(native_alsa.ElemInfo);
    info.type = native_alsa.SNDRV_CTL_ELEM_TYPE_INTEGER;
    info.access = native_alsa.SNDRV_CTL_ELEM_ACCESS_READ | native_alsa.SNDRV_CTL_ELEM_ACCESS_WRITE;
    try std.testing.expect(native_alsa.usable(info, native_alsa.SNDRV_CTL_ELEM_TYPE_INTEGER));
    try std.testing.expect(!native_alsa.usable(info, native_alsa.SNDRV_CTL_ELEM_TYPE_BOOLEAN));

    var write_only = info;
    write_only.access = native_alsa.SNDRV_CTL_ELEM_ACCESS_WRITE;
    try std.testing.expect(!native_alsa.usable(write_only, native_alsa.SNDRV_CTL_ELEM_TYPE_INTEGER));

    var read_only = info;
    read_only.access = native_alsa.SNDRV_CTL_ELEM_ACCESS_READ;
    try std.testing.expect(!native_alsa.usable(read_only, native_alsa.SNDRV_CTL_ELEM_TYPE_INTEGER));

    var inactive = info;
    inactive.access |= native_alsa.SNDRV_CTL_ELEM_ACCESS_INACTIVE;
    try std.testing.expect(!native_alsa.usable(inactive, native_alsa.SNDRV_CTL_ELEM_TYPE_INTEGER));
}

test "validChannelCount accepts 1..128 and rejects zero or over-cap counts" {
    try std.testing.expect(!native_alsa.validChannelCount(0));
    try std.testing.expect(native_alsa.validChannelCount(1));
    try std.testing.expect(native_alsa.validChannelCount(2));
    try std.testing.expect(native_alsa.validChannelCount(128));
    try std.testing.expect(!native_alsa.validChannelCount(129));
    try std.testing.expect(!native_alsa.validChannelCount(1000));
}

test "fillChannels fills every channel up to the 128-value ABI cap" {
    var buf: [128]c_long = @splat(-1);
    const two = native_alsa.fillChannels(&buf, 2, 42);
    try std.testing.expectEqual(@as(usize, 2), two.len);
    try std.testing.expectEqual(@as(c_long, 42), buf[0]);
    try std.testing.expectEqual(@as(c_long, 42), buf[1]);
    try std.testing.expectEqual(@as(c_long, -1), buf[2]);

    var wide: [128]c_long = @splat(-1);
    const clipped = native_alsa.fillChannels(&wide, 200, 7);
    try std.testing.expectEqual(@as(usize, 128), clipped.len);
    try std.testing.expect(std.mem.allEqual(c_long, clipped, 7));
}

test "anyChannelMuted treats a partially muted switch as muted" {
    try std.testing.expect(!native_alsa.anyChannelMuted(&[_]c_long{ 1, 1 }));
    try std.testing.expect(native_alsa.anyChannelMuted(&[_]c_long{ 1, 0 }));
    try std.testing.expect(native_alsa.anyChannelMuted(&[_]c_long{ 0, 1 }));
    try std.testing.expect(native_alsa.anyChannelMuted(&[_]c_long{0}));
    try std.testing.expect(!native_alsa.anyChannelMuted(&[_]c_long{1}));
}
