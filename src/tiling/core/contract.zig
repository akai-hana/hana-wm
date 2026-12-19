//! The tiling subsystem's own contract: the layout registry, its hook set
//! (`Layout`), and the registry helpers. The generic interchange vocabulary
//! (`View`/`List`/`Placement`/`Env`/`HintsView`) is owned by core's
//! `layout_port` and re-exported here so layout modules keep one import.
//!
//! Lives under `src/tiling/` because it is tiling vocabulary. Core, window,
//! bar, and config reach the generic port instead; deleting this subsystem
//! removes the contract with it.

const build_options = @import("build_options");
const model = @import("model");
const port = @import("layout_port");

/// The tiling registry (build-generated), re-exported here so consumers share ONE
/// conditional-import definition instead of copy-pasting the guard. Empty when the
/// tiling subsystem is absent.
///
/// Gated on `has_tiling_registry`, NOT `has_tiling`: the registry module is
/// generated only while at least one layout module binds `Layout`. Deleting every
/// layout file leaves the engine source in place but emits no `tiling_modules`, so
/// a `has_tiling` import would fail to resolve. An empty registry degrades the same
/// way the absent subsystem does: `moduleOf` returns null. This is the file's ONE
/// deliberate edge into a generated implementation module.
///
/// Typed as a SLICE (not inferred): the empty branch is a `*const [0]Layout`, and
/// `&tiling_mods` call sites would then pass a `*const *const [0]Layout` that no
/// longer coerces to `[]const Layout`. A slice type makes both branches coerce
/// uniformly and lets call sites pass the value without `&`.
pub const tiling_mods: []const Layout =
    if (build_options.has_tiling_registry) &@import("tiling_modules").modules else &.{};

/// The neutral layout: registry index 0, the fallback for an unresolvable config
/// layout name and for a restored `kind` that no longer resolves.
pub const default_kind: u8 = port.default_kind;

/// Bounds-checked registry lookup for `kind`; null when out of range (including
/// the absent-tiling empty registry). Takes the registry AS A PARAMETER matching
/// `providerOf`'s shape, so tests inject a fake layout set while production sites
/// pass `tiling_mods` via `moduleOf`. Every consumer wanting a layout module BY
/// INDEX dispatches through this: moduleName/variantCount/compute, the
/// pre-reconcile duty, viewport and fifo metadata, and the handoff restore
/// fallback.
pub fn moduleOfRegistry(mods: []const Layout, kind: u8) ?*const Layout {
    if (kind >= mods.len) return null;
    return &mods[kind];
}

/// Production wrapper over `tiling_mods`, so call sites don't each name the
/// registry; tests wanting a fake registry call `moduleOfRegistry` directly.
pub fn moduleOf(kind: u8) ?*const Layout {
    return moduleOfRegistry(tiling_mods, kind);
}

/// The tiling-layout hook set. Every module under the tiling owner's `modules/`
/// directory binds its `pub const module` to this type. build.zig scans that
/// directory and emits a `tiling_modules` registry; the engine resolves the active
/// layout (a `u8` registry index in `model.LayoutParams.kind`) and dispatches
/// through this contract, so adding a layout is a drop-in file and removing one
/// just shortens the registry.
pub const Layout = struct {
    /// Canonical name ("master", "monocle", ...): config text resolves to the
    /// module by name, and names also drive the cycle order (config order wins).
    name: []const u8 = "",
    /// Placement computation. CONTRACT: must append exactly one placement per window
    /// in `View.order` order — the sink consumes `List` positionally, so a skipped,
    /// duplicated, or reordered window is a silently wrong screen rather than a
    /// visible failure. `tiling.compute` asserts this at the dispatch site.
    compute: ?*const fn (*const View, *List) void = null,
    /// Number of variants this layout exposes for cycle_variant actions.
    variant_count: u8 = 1,
    /// Variant index that toggles "fifo" spawn behavior (master-stack), if any.
    fifo_variant: ?u8 = null,
    /// Parses a config VALUE-STRING (e.g. "lifo", "fifo", "gaps", "gapless",
    /// "relaxed", "rigid") into this layout's variant index (< variant_count), or
    /// null when the string is not one of its values. The module decides which
    /// spellings map to which indices, so variant tables are fully registry-driven.
    /// null = this layout takes no per-variant value strings.
    variant_parse: ?*const fn ([]const u8) ?u8 = null,
    // Scroll viewport addon hooks (only the scroll layout registers them;
    // "is scroll in use" == "the active layout provides these hooks").
    slotWidth: ?*const fn (u16) i32 = null,
    maxOffset: ?*const fn (usize, i32, u16) i32 = null,
    /// Pure pre-reconcile duty: takes `LayoutParams` BY VALUE and returns the
    /// updated params (snap-right on count growth, viewport clamp). The
    /// pipeline choke point applies the delta; layout modules never receive a
    /// mutable pointer into the model.
    preReconcile: ?*const fn (model.LayoutParams, usize, u16) model.LayoutParams = null,
    /// Optional edge-drag split plan; null means the layout has no split knob.
    splitPlan: ?*const fn (
        *const model.Model,
        model.WindowId,
        port.SplitEdge,
        model.Rect,
        model.Rect,
        bool,
    ) ?port.SplitPlan = null,
    // Bar rendering metadata (layout/variants segments render generically).
    icon: ?[]const u8 = null,
    indicators: ?[]const []const u8 = null,
};

/// Generic interchange vocabulary, owned by core's layout port and re-exported
/// here so layout modules keep referring to `contract.View`, `contract.List`, etc.
pub const View = port.Request;
pub const List = port.List;
pub const Placement = port.Placement;
pub const parked_rect: model.Rect = port.parked_rect;
pub const HintsView = port.HintsView;
pub const Env = port.Env;
