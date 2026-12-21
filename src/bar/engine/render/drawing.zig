//! Bar painter/context: one Cairo/Pango context over an X pixmap or a headless
//! test image, plus text/segment painters. XCB fills are ordered before every
//! cairo glyph of a frame (see `fillRect`); C bindings live in `bindings.zig`.

const std = @import("std");
const core = @import("core");
const atoms = @import("atoms");
const requests = @import("requests");
const log = std.log.scoped(.drawing);
const types = @import("types");
const bar_config = @import("bar.config");
const fonts = @import("fonts");
const bindings = @import("bindings");

/// The clock's display format: the configured value or the built-in default.
pub fn clockFormat(config: *const bar_config.Config) []const u8 {
    return config.clock_format orelse types.default_clock_format;
}

inline fn pangoToF64(pango_units: c_int) f64 {
    return @as(f64, @floatFromInt(pango_units)) / bindings.pango_scale;
}

inline fn showLayoutAtBaseline(
    ctx: *bindings.cairo_t,
    layout: *bindings.PangoLayout,
    x: f64,
    baseline: u16,
) void {
    const baseline_f: f64 = @floatFromInt(baseline);
    bindings.cairo_move_to(ctx, x, baseline_f - pangoToF64(bindings.pango_layout_get_baseline(layout)));
    bindings.pango_cairo_show_layout(ctx, layout);
}

/// Saves cairo state and clips to the full-height strip `[x, x + w)`.
inline fn clipStrip(ctx: *bindings.cairo_t, x: u16, w: u16, height: u16) void {
    bindings.cairo_save(ctx);
    bindings.cairo_rectangle(ctx, @floatFromInt(x), 0, @floatFromInt(w), @floatFromInt(height));
    bindings.cairo_clip(ctx);
}

const ValueRange = struct { start: usize, len: usize };

pub fn valueRange(text: []const u8, start: usize, len: usize) ?ValueRange {
    // Empty span collapses to single-colour; a whole-string span is legal.
    if (len == 0) return null;
    // Each bound guards the addition against wrapping in ReleaseFast.
    if (len > text.len) return null;
    if (start >= text.len) return null;
    if (start + len > text.len) return null;
    return .{ .start = start, .len = len };
}

/// A rendered slider label plus its numeric value region (`{pct}` plus a
/// directly-attached literal `%`). `value_len == 0` means no value region.
pub const Label = struct {
    text: []const u8,
    value_start: usize = 0,
    value_len: usize = 0,
};

/// Shared substitution walker for volume/brightness display formats.
pub fn renderLineValue(format: []const u8, pct: u8, state: ?[]const u8, buf: []u8) Label {
    var n: usize = 0;
    var i: usize = 0;
    var value_start: usize = 0;
    var value_len: usize = 0;
    while (i < format.len and n < buf.len) {
        if (format[i] == '{') {
            if (state != null and std.mem.startsWith(u8, format[i..], "{state}")) {
                const s = state.?;
                if (n + s.len > buf.len) break;
                @memcpy(buf[n..][0..s.len], s);
                n += s.len;
                i += 7;
                continue;
            }
            if (std.mem.startsWith(u8, format[i..], "{pct}")) {
                var b: [16]u8 = undefined;
                const ps = std.fmt.bufPrint(&b, "{d}", .{pct}) catch break;
                if (n + ps.len > buf.len) break;
                @memcpy(buf[n..][0..ps.len], ps);
                const ok_percent = i + 5 < format.len and format[i + 5] == '%';
                const span = ps.len + @intFromBool(ok_percent and n + ps.len < buf.len);
                if (value_len == 0) {
                    value_start = n;
                    value_len = span;
                }
                n += ps.len;
                i += 5;
                continue;
            }
        }
        buf[n] = format[i];
        n += 1;
        i += 1;
    }
    return .{ .text = buf[0..n], .value_start = value_start, .value_len = value_len };
}

/// Pango interprets offsets in bytes; callers pass ASCII numerals.
fn foregroundAttr(list: *bindings.PangoAttrList, start: usize, len: usize, rgb: u32) void {
    const scale8to16 = struct {
        fn f(c: u32) u16 {
            return @intCast((c * 0xFFFF) / 0xFF);
        }
    }.f;
    const attr = bindings.pango_attr_foreground_new(
        scale8to16((rgb >> 16) & 0xFF),
        scale8to16((rgb >> 8) & 0xFF),
        scale8to16(rgb & 0xFF),
    ) orelse return;
    attr.start_index = @intCast(start);
    attr.end_index = @intCast(start + len);
    bindings.pango_attr_list_insert(list, attr);
}

fn firstVisualOfDepth(screen: core.Screen, depth: u8) ?*core.xcb.xcb_visualtype_t {
    var di = core.xcb.xcb_screen_allowed_depths_iterator(screen);
    while (di.rem > 0) : (core.xcb.xcb_depth_next(&di)) {
        if (di.data.*.depth != depth) continue;
        const vi = core.xcb.xcb_depth_visuals_iterator(di.data);
        if (vi.rem > 0) return vi.data;
    }
    return null;
}

/// Visual id for `depth`, or null when the screen has none. Callers decide
/// the fallback: the bar must drop ARGB rather than draw through 24-bit.
pub fn findVisualByDepth(screen: core.Screen, depth: u8) ?u32 {
    const vt = firstVisualOfDepth(screen, depth) orelse return null;
    return vt.visual_id;
}

/// Whether a compositor owns `_NET_WM_CM_S0`. Without one, depth-32 windows
/// do not blend alpha, so fills must fall back to opaque straight RGB.
fn compositorActive(conn: core.Connection) bool {
    const atom = atoms.getAtomCached("_NET_WM_CM_S0") orelse return false;
    const owner_cookie = core.xcb.xcb_get_selection_owner(conn, atom);
    const owner_reply = core.xcb.xcb_get_selection_owner_reply(conn, owner_cookie, null) orelse return false;
    defer std.c.free(owner_reply);
    return owner_reply.*.owner != 0;
}

pub const compositor_probe_initial_ms: i32 = 100;
pub const compositor_probe_max_ms: i32 = 1000;

pub fn nextCompositorProbeMs(current: i32) i32 {
    return @min(current *| 2, compositor_probe_max_ms);
}

/// Tracks compositor presence and schedules retry probes after map.
const CompositorProbe = struct {
    conn: core.Connection,
    composited: bool = false,
    probe_at_ms: i64 = 0,
    interval_ms: i32 = compositor_probe_initial_ms,

    fn init(conn: core.Connection) CompositorProbe {
        var probe: CompositorProbe = .{ .conn = conn };
        probe.composited = compositorActive(conn);
        if (!probe.composited) probe.schedule(core.monotonicMs());
        return probe;
    }

    fn schedule(self: *CompositorProbe, now_ms: i64) void {
        self.probe_at_ms = now_ms + self.interval_ms;
    }

    fn refresh(self: *CompositorProbe) bool {
        const now = compositorActive(self.conn);
        if (now == self.composited) return false;
        self.composited = now;
        if (!now) {
            // A stopped compositor can start again: restart the short cadence.
            self.interval_ms = compositor_probe_initial_ms;
            self.schedule(core.monotonicMs());
        }
        return true;
    }

    fn timeoutMs(self: *const CompositorProbe) ?i32 {
        if (self.composited) return null;
        const remaining = self.probe_at_ms - core.monotonicMs();
        return @intCast(std.math.clamp(remaining, 0, std.math.maxInt(i32)));
    }

    fn maybeRefresh(self: *CompositorProbe) bool {
        if (self.composited) return false;
        const now = core.monotonicMs();
        if (now < self.probe_at_ms) return false;
        if (compositorActive(self.conn)) {
            self.composited = true;
            return true;
        }
        self.interval_ms = nextCompositorProbeMs(self.interval_ms);
        self.schedule(now);
        return false;
    }
};

/// The two drawing targets: a real X pixmap blitted to `window`, or a
/// headless image used by tests. Only the X variant owns wire handles.
const XTarget = struct {
    conn: core.Connection,
    /// Copy destination in `blit`.
    window: u32,
    /// Off-screen pixmap; all drawing targets this.
    pixmap: u32,
    /// GC used by `fillRect`.
    gc: u32,
    /// Separate GC used exclusively for the `xcb_copy_area` blit.
    copy_gc: u32,
    is_argb: bool = false,
    /// ARGB surfaces track the compositor; non-ARGB surfaces never blend alpha.
    probe: ?CompositorProbe = null,
    /// Global alpha multiplier for XCB fills (0xFF = no global fade).
    alpha_u8: u8 = 0xFF,
    /// Cached GC foreground: skips xcb_change_gc when unchanged.
    last_gc_color: ?u32 = null,
    /// True once this frame has issued its first XCB fill.
    xcb_filled_this_frame: bool = false,

    fn composited(self: *const XTarget) bool {
        return self.probe != null and self.probe.?.composited;
    }
};

const Target = union(enum) {
    x: XTarget,
    image,
};

pub const DrawContext = struct {
    cairo_surface: *bindings.cairo_surface_t,
    ctx: *bindings.cairo_t,
    height: u16,
    last_color: ?types.Color = null,
    target: Target,
    /// Pango font state: layout, descriptions, metrics, sized-font cache.
    fonts: fonts.FontBook,

    fn create(
        allocator: std.mem.Allocator,
        cairo_surface: *bindings.cairo_surface_t,
        ctx: *bindings.cairo_t,
        height: u16,
        target: Target,
        dpi: f32,
    ) !*DrawContext {
        var book = try fonts.FontBook.initBook(allocator, ctx, dpi);
        errdefer book.deinit();
        const dc = try allocator.create(DrawContext);
        dc.* = .{
            .cairo_surface = cairo_surface,
            .ctx = ctx,
            .height = height,
            .target = target,
            .fonts = book,
        };
        return dc;
    }

    pub fn initWithVisual(
        allocator: std.mem.Allocator,
        conn: core.Connection,
        window: u32,
        width: u16,
        height: u16,
        visual_id: ?u32,
        dpi: f32,
        is_argb: bool,
        transparency: f32,
    ) !*DrawContext {
        const setup = core.xcb.xcb_get_setup(conn);
        const screen = core.xcb.xcb_setup_roots_iterator(setup).data;

        // CreatePixmap requires a concrete depth: COPY_FROM_PARENT fails here.
        const depth: u8 = if (is_argb) 32 else screen.*.root_depth;
        const visual_type = try resolveVisualType(conn, screen, visual_id, depth);

        const pixmap = createXcbPixmap(conn, depth, window, width, height);
        errdefer _ = core.xcb.xcb_free_pixmap(conn, pixmap);

        const cairo_surface = bindings.cairo_xcb_surface_create(
            conn,
            pixmap,
            visual_type,
            @intCast(width),
            @intCast(height),
        ) orelse return error.CairoSurfaceCreateFailed;
        errdefer bindings.cairo_surface_destroy(cairo_surface);

        const ctx = bindings.cairo_create(cairo_surface) orelse return error.CairoCreateFailed;
        errdefer bindings.cairo_destroy(ctx);

        // Fire both GC-create requests before blocking on either reply so
        // they land in the same TCP segment.
        const gc = core.xcb.xcb_generate_id(conn);
        errdefer _ = core.xcb.xcb_free_gc(conn, gc);
        const copy_gc = core.xcb.xcb_generate_id(conn);
        errdefer _ = core.xcb.xcb_free_gc(conn, copy_gc);
        const gc_cookie = core.xcb.xcb_create_gc_checked(conn, gc, pixmap, 0, null);
        const copy_gc_cookie = core.xcb.xcb_create_gc_checked(conn, copy_gc, window, 0, null);
        for ([_]core.xcb.xcb_void_cookie_t{ gc_cookie, copy_gc_cookie }) |cookie| {
            if (core.xcb.xcb_request_check(conn, cookie)) |err| {
                std.c.free(err);
                return error.GCCreationFailed;
            }
        }

        return create(allocator, cairo_surface, ctx, height, .{ .x = .{
            .conn = conn,
            .window = window,
            .pixmap = pixmap,
            .gc = gc,
            .copy_gc = copy_gc,
            .is_argb = is_argb,
            .probe = if (is_argb) CompositorProbe.init(conn) else null,
            .alpha_u8 = if (is_argb)
                @intFromFloat(@round(std.math.clamp(transparency, 0.0, 1.0) * 255.0))
            else
                0xFF,
        } }, dpi);
    }

    /// Headless construction over an image surface for tests without a display.
    pub fn initImage(
        allocator: std.mem.Allocator,
        width: u16,
        height: u16,
        dpi: f32,
    ) !*DrawContext {
        const cairo_surface = bindings.cairo_image_surface_create(
            .ARGB32,
            @intCast(width),
            @intCast(height),
        ) orelse return error.CairoSurfaceCreateFailed;
        errdefer bindings.cairo_surface_destroy(cairo_surface);
        const ctx = bindings.cairo_create(cairo_surface) orelse return error.CairoCreateFailed;
        errdefer bindings.cairo_destroy(ctx);
        return create(allocator, cairo_surface, ctx, height, .image, dpi);
    }

    pub fn deinit(self: *DrawContext) void {
        self.fonts.deinit();
        switch (self.target) {
            .x => |x| {
                _ = core.xcb.xcb_free_gc(x.conn, x.gc);
                _ = core.xcb.xcb_free_gc(x.conn, x.copy_gc);
                bindings.cairo_destroy(self.ctx);
                // Destroy surface before pixmap: Cairo holds a reference.
                bindings.cairo_surface_destroy(self.cairo_surface);
                _ = core.xcb.xcb_free_pixmap(x.conn, x.pixmap);
            },
            .image => {
                bindings.cairo_destroy(self.ctx);
                bindings.cairo_surface_destroy(self.cairo_surface);
            },
        }
        self.fonts.allocator.destroy(self);
    }

    pub inline fn setColor(self: *DrawContext, color: types.Color) void {
        if (self.last_color) |last| if (last.eql(color)) return;
        setCairoColor(self.ctx, color.raw());
        self.last_color = color;
    }

    pub fn refreshCompositor(self: *DrawContext) bool {
        return switch (self.target) {
            .image => false,
            .x => |*x| if (x.probe) |*probe| probe.refresh() else false,
        };
    }

    pub fn compositorProbeTimeoutMs(self: *const DrawContext) ?i32 {
        return switch (self.target) {
            .image => null,
            .x => |*x| if (x.probe) |*probe| probe.timeoutMs() else null,
        };
    }

    pub fn maybeRefreshCompositor(self: *DrawContext) bool {
        return switch (self.target) {
            .image => false,
            .x => |*x| if (x.probe) |*probe| probe.maybeRefresh() else false,
        };
    }

    /// Paint-order rule: XCB fills land on the wire before every cairo glyph
    /// of the frame (glyphs buffer until blit), so fills work as backgrounds
    /// regardless of call order. The first XCB write quiesces cairo first.
    pub fn fillRect(self: *DrawContext, x: u16, y: u16, width: u16, height: u16, color: types.Color) void {
        switch (self.target) {
            .image => {
                self.setColor(color);
                bindings.cairo_rectangle(
                    self.ctx,
                    @floatFromInt(x),
                    @floatFromInt(y),
                    @floatFromInt(width),
                    @floatFromInt(height),
                );
                bindings.cairo_fill(self.ctx);
            },
            .x => {
                const s = &self.target.x;
                if (!s.xcb_filled_this_frame) {
                    bindings.cairo_surface_flush(self.cairo_surface);
                    s.xcb_filled_this_frame = true;
                }
                const packed_color = packFill(color, s.alpha_u8, s.is_argb, s.composited());
                if (s.last_gc_color != packed_color) {
                    _ = core.xcb.xcb_change_gc(
                        s.conn,
                        s.gc,
                        core.xcb.XCB_GC_FOREGROUND,
                        &[_]u32{packed_color},
                    );
                    s.last_gc_color = packed_color;
                }
                const rect = core.xcb.xcb_rectangle_t{
                    .x = @intCast(x),
                    .y = @intCast(y),
                    .width = width,
                    .height = height,
                };
                _ = core.xcb.xcb_poly_fill_rectangle(s.conn, s.pixmap, s.gc, 1, &rect);
            },
        }
    }

    inline fn blitImpl(self: *DrawContext, x: u16, w: u16, comptime flush: bool) void {
        // Flushing cairo sends this frame's glyphs after its fills and re-arms
        // the one-shot quiesce for the next frame.
        bindings.cairo_surface_flush(self.cairo_surface);
        switch (self.target) {
            .image => {},
            .x => {
                const s = &self.target.x;
                s.xcb_filled_this_frame = false;
                _ = core.xcb.xcb_copy_area(
                    s.conn,
                    s.pixmap,
                    s.window,
                    s.copy_gc,
                    @intCast(x),
                    0,
                    @intCast(x),
                    0,
                    w,
                    self.height,
                );
                if (flush) requests.flush(s.conn);
            },
        }
    }

    /// Region xcb_copy_area enqueued but not flushed (safe inside server grab).
    pub fn queueBlit(self: *DrawContext, x: u16, w: u16) void {
        if (w == 0) return;
        self.blitImpl(x, w, false);
    }

    /// Region copy with immediate flush for timer-driven paths.
    pub fn blitRegion(self: *DrawContext, x: u16, w: u16) void {
        self.blitImpl(x, w, true);
    }

    inline fn paintRun(self: *DrawContext, run: *fonts.TextRun, x: u16, y: u16, color: types.Color) void {
        const l = run.layout orelse return;
        self.setColor(color);
        showLayoutAtBaseline(self.ctx, l, @floatFromInt(x), y);
    }

    /// Draws `text` with its top at `y_top`, in a size-suffixed font.
    pub fn drawTextSized(
        self: *DrawContext,
        x: u16,
        y_top: u16,
        text: []const u8,
        size_px: u16,
        color: types.Color,
    ) !void {
        var run = self.fonts.beginRun(text, .{}, size_px);
        defer run.deinit();
        const l = run.layout orelse return error.NoFont;

        var ink_rect: bindings.PangoRectangle = undefined;
        bindings.pango_layout_get_extents(l, &ink_rect, null);

        self.setColor(color);
        bindings.cairo_move_to(
            self.ctx,
            @floatFromInt(x),
            @as(f64, @floatFromInt(y_top)) - pangoToF64(ink_rect.y),
        );
        bindings.pango_cairo_show_layout(self.ctx, l);
    }

    /// Draws `text` with left edge `x` and baseline `y`; degrades to nothing.
    pub fn drawText(self: *DrawContext, x: u16, y: u16, text: []const u8, color: types.Color) void {
        self.drawTextImpl(x, y, text, null, color, .{});
    }

    /// Draws `text` at each position, clipped to [clip_x, clip_x + clip_w).
    pub fn drawTextScrolled(
        self: *DrawContext,
        clip_x: u16,
        clip_w: u16,
        y: u16,
        x_positions: [2]f64,
        text: []const u8,
        color: types.Color,
    ) void {
        // One shared run guarantees both marquee copies use identical state.
        var run = self.fonts.beginRun(text, .{}, null);
        defer run.deinit();
        const l = run.layout orelse return;
        self.setColor(color);
        clipStrip(self.ctx, clip_x, clip_w, self.height);
        defer bindings.cairo_restore(self.ctx);
        for (x_positions) |x| showLayoutAtBaseline(self.ctx, l, x, y);
    }

    /// Draws `text` ellipsized to `max_width` at (x, y), clipped to the cell.
    pub fn drawTextEllipsis(
        self: *DrawContext,
        x: u16,
        y: u16,
        text: []const u8,
        max_width: u16,
        color: types.Color,
    ) void {
        if (max_width == 0) return;
        clipStrip(self.ctx, x, max_width, self.height);
        defer {
            bindings.cairo_restore(self.ctx);
            // cairo_restore reinstates the source from before the clip's save,
            // while drawTextImpl below cached the clipped run's color. Drop
            // the cache so the next run re-applies its color instead of
            // trusting a stale equality.
            self.last_color = null;
        }
        self.drawTextImpl(x, y, text, max_width, color, .{});
    }

    inline fn drawTextImpl(
        self: *DrawContext,
        x: u16,
        y: u16,
        text: []const u8,
        max_width: ?u16,
        color: types.Color,
        props: bar_config.SegmentProps,
    ) void {
        var run = self.fonts.beginRun(text, props, props.size);
        defer run.deinit();
        if (max_width) |w| {
            if (run.layout) |l| {
                bindings.pango_layout_set_width(l, @as(i32, w) * bindings.pango_scale);
                bindings.pango_layout_set_ellipsize(l, bindings.PangoEllipsizeMode.END);
            }
        }
        self.paintRun(&run, x, y, color);
    }

    pub fn drawTextStyled(
        self: *DrawContext,
        x: u16,
        y: u16,
        text: []const u8,
        color: types.Color,
        props: bar_config.SegmentProps,
    ) void {
        self.drawTextImpl(x, y, text, null, color, props);
    }

    pub fn baselineY(self: *DrawContext, bar_height: u16) u16 {
        const asc, const desc = self.fonts.getMetrics();
        const top_pad: i32 = @max(0, @divTrunc(@as(i32, bar_height) - (asc + desc), 2));
        return @intCast(top_pad + asc);
    }

    const ValuePaint = struct {
        range: ValueRange,
        color: types.Color,
    };

    /// One run measures and paints so reserved width and painted styling come
    /// from one derivation. `min_w` forces the background to span at least
    /// that width so a scoped repaint of a shrunken segment wipes its slot.
    fn paintedSegment(
        self: *DrawContext,
        x: u16,
        height: u16,
        text: []const u8,
        padding: u16,
        fg: types.Color,
        min_w: ?u16,
        props: bar_config.SegmentProps,
        value: ?ValuePaint,
    ) !u16 {
        var run = self.fonts.beginRun(text, props, props.size);
        defer run.deinit();
        if (value) |v| {
            if (run.layout) |l| {
                const attrs = run.attrs orelse blk: {
                    const fresh = bindings.pango_attr_list_new() orelse return x;
                    bindings.pango_layout_set_attributes(l, fresh);
                    run.attrs = fresh;
                    break :blk fresh;
                };
                foregroundAttr(attrs, v.range.start, v.range.len, v.color.raw());
            }
        }
        const text_w = run.measure();
        const width: u16 = (if (min_w) |m| @max(text_w, m) else text_w) + padding * 2;
        self.paintRun(&run, x + padding, self.baselineY(height), fg);
        return x + width;
    }

    /// Paints a segment background only when it differs from the bar default.
    pub fn paintSegmentBg(
        self: *DrawContext,
        config: *const bar_config.Config,
        x: u16,
        y: u16,
        width: u16,
        height: u16,
        bg: types.Color,
    ) void {
        if (bg.eql(config.bg)) return;
        self.fillRect(x, y, width, height, bg);
    }

    pub fn measureTextWidth(self: *DrawContext, text: []const u8) u16 {
        return self.fonts.measureTextWidth(text);
    }

    pub fn measureTextWidthStyled(self: *DrawContext, text: []const u8, props: bar_config.SegmentProps) u16 {
        return self.fonts.measureTextWidthStyled(text, props);
    }

    pub fn metrics(self: *DrawContext) struct { i16, i16 } {
        return self.fonts.getMetrics();
    }
};

/// Packs a fill color for the XCB GC. Six-digit colors keep the legacy
/// straight-alpha encoding (RGB contributes at every global alpha); explicit
/// alpha colors are premultiplied. Without a compositor, fills degrade to
/// opaque straight RGB.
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

/// Premultiplies a straight-alpha 0xAARRGGBB color, rounded per channel.
pub inline fn premultiply(color: u32, alpha: u8) u32 {
    const a: u32 = alpha;
    const r = (((color >> 16) & 0xFF) * a + 127) / 255;
    const g = (((color >> 8) & 0xFF) * a + 127) / 255;
    const b = ((color & 0xFF) * a + 127) / 255;
    return (a << 24) | (r << 16) | (g << 8) | b;
}

inline fn setCairoColor(ctx: *bindings.cairo_t, color: u32) void {
    const a = @as(f64, @floatFromInt((color >> 24) & 0xFF)) / 255.0;
    const r = @as(f64, @floatFromInt((color >> 16) & 0xFF)) / 255.0;
    const g = @as(f64, @floatFromInt((color >> 8) & 0xFF)) / 255.0;
    const b = @as(f64, @floatFromInt(color & 0xFF)) / 255.0;
    bindings.cairo_set_source_rgba(ctx, r, g, b, a);
}

inline fn createXcbPixmap(conn: core.Connection, depth: u8, drawable: u32, w: u16, h: u16) u32 {
    const pixmap = core.xcb.xcb_generate_id(conn);
    _ = core.xcb.xcb_create_pixmap(conn, depth, pixmap, drawable, w, h);
    return pixmap;
}

/// Visual matching `visual_id` across all screens, else one matching `depth`.
fn resolveVisualType(
    conn: core.Connection,
    screen: core.Screen,
    visual_id: ?u32,
    depth: u8,
) !*core.xcb.xcb_visualtype_t {
    if (visual_id) |vid| {
        var si = core.xcb.xcb_setup_roots_iterator(core.xcb.xcb_get_setup(conn));
        while (si.rem > 0) : (core.xcb.xcb_screen_next(&si)) {
            var di = core.xcb.xcb_screen_allowed_depths_iterator(si.data);
            while (di.rem > 0) : (core.xcb.xcb_depth_next(&di)) {
                var vi = core.xcb.xcb_depth_visuals_iterator(di.data);
                while (vi.rem > 0) : (core.xcb.xcb_visualtype_next(&vi))
                    if (vi.data.*.visual_id == vid) return vi.data;
            }
        }
    }
    // Fallback matches pixmap depth to avoid BadMatch on mismatched visuals.
    return firstVisualOfDepth(screen, depth) orelse error.NoVisuals;
}

/// Draws `text` with scaled segment padding and bar colors. `cover_text` makes
/// the background span at least its measured width so scoped repaints wipe a
/// narrower prior slot (the clock's mode changes).
pub fn drawPaddedSegment(
    dc: *DrawContext,
    config: *const bar_config.Config,
    height: u16,
    x: u16,
    segment_name: []const u8,
    text: []const u8,
    cover_text: ?[]const u8,
    props: bar_config.SegmentProps,
) !u16 {
    const padding = config.scaledSegmentPadding(height);
    return dc.paintedSegment(
        x,
        height,
        text,
        padding,
        config.segmentFg(segment_name),
        if (cover_text) |ct| dc.measureTextWidthStyled(ct, props) else null,
        props,
        null,
    );
}

/// Like `drawPaddedSegment`, but paints the byte span `[value_start,
/// value_start + value_len)` in the segment's value color. The width comes
/// from the whole string so the reserved slot never changes with value color.
pub fn drawPaddedSegmentValue(
    dc: *DrawContext,
    config: *const bar_config.Config,
    height: u16,
    x: u16,
    segment_name: []const u8,
    text: []const u8,
    value_start: usize,
    value_len: usize,
    props: bar_config.SegmentProps,
) !u16 {
    const padding = config.scaledSegmentPadding(height);
    const fg = config.segmentFg(segment_name);
    const value: ?DrawContext.ValuePaint = if (valueRange(text, value_start, value_len)) |range| .{
        .range = range,
        .color = config.segmentValueFg(segment_name),
    } else null;
    return dc.paintedSegment(x, height, text, padding, fg, null, props, value);
}

/// Loads the configured fonts into `dc`. `allocator`/`font_names` are passed
/// in rather than read from global state so the caller owns the source of truth.
pub fn loadBarFonts(dc: *DrawContext, allocator: std.mem.Allocator, font_names: []const []const u8, font_size: u16) !void {
    var sized = try fonts.SizedFontList.build(allocator, font_names, font_size);
    defer sized.deinit();
    if (sized.items.len == 0) return;
    try dc.fonts.loadFonts(sized.items);
    if (sized.items.len > 1) log.info("Loaded {} fonts with fallback support", .{sized.items.len});
}
