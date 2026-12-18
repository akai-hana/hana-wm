//! Slider control segments (volume, brightness, ...) -- the package core.
//! Every control sub in this directory is promoted to its OWN bar segment
//! ("volume", "brightness", ...) via `segmentFor(i)`, so each control is
//! selected, ordered, and spaced independently in `[bar.layout.*]` -- there
//! is no aggregate "slider" belt any more.
//!
//! This eponymous file is the package core:
//!   - `Sub` and the `Write`/`CommitCost` vocabulary live in the leaf
//!     `sub.zig`, shared by this core and the interaction shell, so the
//!     contract never depends on the generated registry. `Throttle` is
//!     declared by the shell and re-exported here so every control, test and
//!     the plugin template keep naming one package (mode and latency class
//!     are contract-visible vocabulary; the scheduler that switches on them
//!     is machinery).
//!   - `subs` comes from the generated `slider_subs` registry (file presence
//!     + self-declared role: a sibling without `pub const sub` is a private
//!     implementation file, never a bound addon).
//!   - the pct<->range map (`rawFromPct` / `clampPct` / `pctFromRaw`, plus the
//!     `level.pctFromSlot` re-export the pure test shares).
//!   - `segmentFor(i)` builds the `contract.Segment` the bar places for
//!     control `i`; build.zig emits one entry per discovered control with a
//!     `pub const sub`, and its hooks reach into `shell.zig` (one-way:
//!     core -> shell).
//!
//! Everything not contract, map or binding lives beside this file:
//!   - `shell.zig` -- the interaction shell (slot hit-test, exclusive
//!     press-hold drag, wheel steps, one-shot applies), the poll loop, the
//!     commit scheduler, and the per-segment lifecycle (arm-on-first-draw,
//!     poll deadline, dirty redraw, painted-width tracking) configured through
//!     `engine/polled_segment.zig`, which slider shares with systatus;
//!   - `spawn_capture.zig` -- the `/bin/sh` racers each control runs its
//!     spawned commands through (allocation-free, inlined);
//!   - `bar/render/drawing.zig` -- the format walker (`renderLineValue`) and
//!     the `Label` a control renders with.
//! A control keeps its OWN truth (backend handles, cached state, format); the
//! core addresses it through hooks -- `read`/`pct`/`preview`/`commit`/`apply`.

const std = @import("std");
const bar_config = @import("bar.config");
const contract = @import("bar.contract");
const level = @import("level");
const shell = @import("shell");
const submod = @import("sub");

/// Public for the unit tests: the registry is build-generated, and a test that
/// hardcoded a control name would break whenever one is added or removed.
pub const subs = @import("bar.slider_subs").subs;

/// The single pct↔range linear map shared by every control backend: maps a
/// raw level on the control's [min..max] scale onto 0-100 percent (and back),
/// nearest-rounding in both directions. Nearest rounding is NOT lossless at
/// odd spans: 50 % of 0..87 writes raw 44, which reads back as 51 %, and a
/// 0..15 span maps small whole percents back onto the same raw value. Callers
/// must not assume a written percent round-trips exactly. A degenerate
/// (zero-length or inverted) range maps the range floor on write and 0 on
/// read.
pub fn rawFromPct(comptime T: type, pct: u8, min: T, max: T) T {
    if (max <= min) return min;
    const span: i128 = @as(i128, max) - @as(i128, min);
    const lead: i128 = @min(@divTrunc(@as(i128, clampPct(pct)) * span + 50, 100), span);
    return @intCast(@as(i128, min) + lead);
}

/// The one clamp every level passes: 0-100 % is all the backend ever
/// receives. Every commit/write mode MUST go through this function -- clamping
/// in each module would let a preview path that forgets to clamp display a
/// level the backend then refuses.
pub fn clampPct(v: u8) u8 {
    return @min(v, 100);
}

/// Inverse of `rawFromPct` (the shared map): raw value onto the 0-100 scale.
pub fn pctFromRaw(comptime T: type, raw: T, min: T, max: T) u8 {
    if (max <= min) return 0;
    const span: i128 = @as(i128, max) - @as(i128, min);
    const off: i128 = std.math.clamp(@as(i128, raw) - @as(i128, min), 0, span);
    const pct: i128 = @divTrunc(off * 100 + @divTrunc(span, 2), span);
    return @intCast(@min(pct, 100));
}

// The slider surface is a closed-core / open-module system, like every
// surface in this tree:
//
//   - The CLOSED CORE is this file: the `Sub` contract, the pct map and the
//     `segmentFor` binding; the generic per-control render/interaction/poll/
//     commit shell sits beside it in `shell.zig`. The core never names a
//     control module; every control is reached through `subs`, the generated
//     registry (see build.zig's `buildSubsRegistryModule`).
//
//   - The OPEN MODULES are the siblings that bind `pub const sub: Sub`.
//     Siblings WITHOUT the binding are private implementation files:
//     importable by stem, never bound. Membership in `subs` -- and therefore
//     a bar segment named after the control -- comes from FILE PRESENCE plus
//     self-declared role, so adding a control is drop a file.

pub const Sub = submod.Sub;
pub const Binding = Sub;

/// Linear slider mapping across a slot; defined in `level.zig`, which is not
/// a slider concept -- every horizontal meter needs it, and the zero-width-slot
/// rule and the far-edge saturation must be right in one place. This
/// re-export keeps the slider's own name working, so the pure test and the
/// core keep the same entry point.
pub const pctFromSlot = level.pctFromSlot;

// Declared by the leaf contract module (`sub.zig`) and re-exported here,
// alongside the shell's `Throttle`, so one package answers `slider.Sub`,
// `slider.Write`, `slider.CommitCost` and `slider.Throttle` for every caller.
pub const Write = submod.Write;
pub const CommitCost = submod.CommitCost;
pub const Throttle = shell.Throttle;

/// Contract queries over one `Sub`, implemented in the shell (which owns the
/// registry elements they read through); wrappers keep the core's `Sub` in
/// the signature so a fake sub still exercises both directions.
pub fn subPresent(sub: Sub) bool {
    return shell.subPresent(sub);
}

pub fn subLevel(sub: Sub) ?u8 {
    return shell.subLevel(sub);
}

pub fn subLevelOrZero(sub: Sub) u8 {
    return shell.subLevelOrZero(sub);
}

/// The bar-module binding for control `i` (comptime so each instantiation is
/// a distinct segment with its own hooks into `subs[i]`'s state). Emitted by
/// build.zig per discovered control with a `pub const sub`, in the same
/// alphabetical order as `subs`.
pub fn segmentFor(comptime i: usize) contract.Segment {
    const Hooks = struct {
        fn poll() i32 {
            return shell.pollDeadlineMsFor(i);
        }
        fn wakeup() void {
            return shell.onPollWakeupFor(i);
        }
        fn redraw() bool {
            return shell.consumeRedrawRequestFor(i);
        }
        fn naturalWidth(frame: *const contract.Frame, fallback: u16) u16 {
            return shell.naturalWidthFor(i, frame, fallback);
        }
        fn draw(ctx: *contract.DrawCtx, x: u16) anyerror!contract.Painted {
            return shell.drawFor(i, ctx, x);
        }
        fn onPainted(width: u16) void {
            shell.onPaintedFor(i, width);
        }
        fn onClick(ctx: *const contract.ClickCtx) bool {
            return shell.onClickFor(i, ctx);
        }
        fn onScroll(dir: i8, request_redraw: *const fn () void) bool {
            return shell.onScrollFor(i, dir, request_redraw);
        }
        fn onDragMotion(offset: u16, request_redraw: *const fn () void) bool {
            return shell.onDragMotionFor(i, offset, request_redraw);
        }
        fn onDragEnd(request_redraw: *const fn () void) void {
            return shell.onDragEndFor(i, request_redraw);
        }
        fn invalidate() void {
            shell.invalidateFor(i);
        }
    };
    return .{
        .name = subs[i].name,
        .clickable = true,
        .pollTimeoutMs = Hooks.poll,
        .onPollWakeup = Hooks.wakeup,
        .consumeRedrawRequest = Hooks.redraw,
        .naturalWidth = Hooks.naturalWidth,
        .draw = Hooks.draw,
        .onPainted = Hooks.onPainted,
        .onClick = Hooks.onClick,
        .onScroll = Hooks.onScroll,
        .onDragMotion = Hooks.onDragMotion,
        .onDragEnd = Hooks.onDragEnd,
        .invalidate = Hooks.invalidate,
        .invalidateReloadCaches = Hooks.invalidate,
    };
}
