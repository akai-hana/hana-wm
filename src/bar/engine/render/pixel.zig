//! Bar fill-color packing for plain RGB, ARGB, and premultiplied compositor surfaces.

const types = @import("types");

pub inline fn packFill(color: types.Color, global_alpha: u8, is_argb: bool, composited: bool) u32 {
    const argb = color.raw();
    if (!is_argb) return argb & 0x00FF_FFFF;
    if (!composited) return 0xFF00_0000 | (argb & 0x00FF_FFFF);
    if (color.explicit_alpha) {
        const alpha = types.alphaOf(color);
        return premultiply(argb, alpha);
    }
    return (@as(u32, global_alpha) << 24) | (argb & 0x00FF_FFFF);
}

pub inline fn premultiply(color: u32, alpha: u8) u32 {
    const a: u32 = alpha;
    const r = (((color >> 16) & 0xFF) * a + 127) / 255;
    const g = (((color >> 8) & 0xFF) * a + 127) / 255;
    const b = ((color & 0xFF) * a + 127) / 255;
    return (a << 24) | (r << 16) | (g << 8) | b;
}
