//! Regression: the DrawContext color cache must stay in sync with Cairo
//! across the clipped-text save/restore path.
// build-gate: bar

const std = @import("std");
const testing = std.testing;
const types = @import("types");
const drawing = @import("drawing");
const bindings = @import("bindings");

test "ellipsized text does not leave a stale cached color" {
    const alloc = testing.allocator;
    const dc = try drawing.DrawContext.initImage(alloc, 160, 60, 96.0);
    defer dc.deinit();
    try drawing.loadBarFonts(dc, alloc, &.{"monospace"}, 14);

    const black = types.Color.legacy(0xFF_000000);
    const green = types.Color.legacy(0xFF_00FF00);
    dc.fillRect(0, 0, 160, 60, black);

    const baseline = dc.baselineY(60);
    // The ellipsized draw saves Cairo state with black as the source, paints
    // its clipped run in green, then restores the source to black.
    dc.drawTextEllipsis(0, baseline, "MMMM", 8, green);
    // This next draw asks for green. If the cache still holds green from the
    // clipped run, setColor skips setting it and the text paints in black.
    dc.drawText(100, baseline, "MMMM", green);

    bindings.cairo_surface_flush(dc.cairo_surface);
    const data = bindings.cairo_image_surface_get_data(dc.cairo_surface) orelse
        return error.NoImageData;
    const stride: usize = @intCast(bindings.cairo_image_surface_get_stride(dc.cairo_surface));
    var max_green: u8 = 0;
    for (0..60) |y| {
        for (100..160) |x| {
            const p = data + y * stride + x * 4;
            if (p[1] > max_green) max_green = p[1];
        }
    }
    try testing.expect(max_green > 0);
}
