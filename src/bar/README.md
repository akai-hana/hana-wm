# Bar
*Independent engine*

The status bar is hana's optional, replaceable bar engine. `bar.zig` owns the
lifecycle and the uniform loops over the generated `bar_modules` registry; it
carries no segment logic of its own.

## Layout

- `bar.zig` creates and destroys the bar window, folds dirty state, and drives
  the per-batch update (`updateIfDirty`).
- `core/contract.zig` (module `bar.contract`) is the segment hook set
  (`Segment`, `Frame`, `Painted`, `ClickCtx`, `BarOverlay`, `DirtySources`,
  opaque `KeyPressEvent`). It is X-free and feature-free.
- `core/config.zig` parses the `[bar]` subtree: scalar knobs plus the
  non-scalar pieces (fonts, icons, layout columns). `core/config_types.zig`
  holds the parsed config types and their owned-string cleanup;
  `core/validate.zig` checks layout segment names against the compiled
  registry.
- `engine/state.zig` holds the live `State`/`Bar` handle and the shared `gBar`
  pointer. It is a leaf, so `engine/render/` and `engine/wire/` can read it
  without importing `bar.zig`.
- `engine/segment.zig` provides the registry helpers: capability sets, hook
  runners, and the shared segment bounds.
- `engine/render/` turns model facts and dirty bits into a painted bar:
  `render.zig` (draw submission, row planning, scoped repaints),
  `drawing.zig` (Cairo/Pango context over a pixmap or headless surface),
  `fonts.zig` (font state, measurement cache, metrics), `bindings.zig` (raw
  C bindings), `text_format.zig` (span expansion and bounds),
  `pixel.zig` (fill-color packing), and `compositor_probe.zig` (compositor
  detection with backoff).
- `engine/visibility.zig` is the pure show/hide policy; the wire calls stay in
  `bar.zig`.
- `engine/wire/` is the X11 edge: `win.zig` for window setup and EWMH
  properties, `input_events.zig` for input.
- `engine/polled_segment.zig` is the shared read/repaint scheduler used by
  polled modules and slider controls.
- `modules/prompt/line_editor.zig` holds the pure prompt line-editor state and
  UTF-8/key-handling helpers; `prompt.zig` keeps rendering, completion,
  lifecycle, and the addon registry.

`core/` and `engine/` are naming tiers. `src/bar/core/<name>.zig` and
`src/bar/modules/**/<name>.zig` register as `bar.<name>` in the flat module
namespace, so files there carry role-only names; `engine/` holds implementation
detail and `modules/` holds the drop-in segments.

## Segments

A standalone segment under `src/bar/modules/` exports `pub const module`
bound to `bar.contract.Segment`. Packages group addons around a core component:
the core file exports `pub const Binding`, each optional sibling exports
`pub const sub`, and the core adds either `pub const segments` keyed to those
bindings (`slider/`, `systatus/`) or its own `pub const module`
(`title/`, `prompt/`). `build.zig`'s single source walk emits `bar_modules`
(plus `<core>_subs` registries for packages), so adding or removing a segment
or component is a file move plus a recompile.

A readout with nothing to show (no battery, unreadable file) returns
`Painted.nothing`: zero width, still a success. A failed draw is a separate
outcome, and the bar substitutes its fallback for that segment.

The bar is optional: delete `src/bar/` and the rest of hana still builds.
