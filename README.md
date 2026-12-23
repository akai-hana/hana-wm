<div align="center">

# hana【花】
###### A modular X11 Window Manager written in Zig.

![](https://github.com/akai-hana/assets/blob/d1593f11eafa6a76944396aae454130d3071923b/demos/hana.gif)

</div>

---

# Contents

- [Introduction](#introduction)
    - [About 花](#about-花)
    - [Motivations](#motivations)
    - [Overview](#overview)
        - [Core](#core)
        - [Systems](#systems)
        - [Modules](#modules)
        - [Build](#build)
    - [Config](#config)
        - [Discovery](#discovery)
        - [Checking](#checking)
- [**Installation**](#installation)
    - [Extras](#extras)
- [Features](#features)
    - [Limitations](#limitations)
- [Architecture](#architecture)
    - [Layers](#layers)
    - [State](#state)
    - [Workspaces](#workspaces)
- [Development](#development)
    - [Dev loop](#dev-loop)
    - [Tests](#tests)
        - [Harness](#harness)
    - [Extending hana](#extending-hana)
- [License](#license)

---

# Introduction

## About 花

**hana** is a dynamic X window manager written in Zig, focused on **comfort** and **flexibility**. \
It includes tiling and floating window management, an integrated status bar, TOML configuration, and binary/config hot-reloading.

**This WM is fully modular.** All the different components are divided into systems and modules, and organized in a hierarchical dir structure, with the build system wiring them up on comptime. Any system or module that isn't strictly necessary can be removed from the dir structure, and the binary will exclude them on recompilation (This is also how you disable some features).

---

## Motivations

- **Extensions as codefiles.** hana started from my love of [dwm](https://dwm.suckless.org/) and my dislike of how its patches extend it. I wanted extensions to be self-contained as codefiles: no patching over existing code, and every extension detachable on its own.
- **Comfort.** Recompiling the whole WM for every config change felt tedious. hana's config is TOML-like and hot-reloadable.
- **Hot-reloading.** Both the config and the binary hot-reload: add or remove a system or module, recompile, and reload the new binary in place.
- **Open to new modules.** The same interfaces that keep systems independent also let anyone write new modules. Templates are available in [`contrib/plugin-template/`](contrib/plugin-template/).

---

## Overview

hana seeks to be as flexible a window manager as possible.

One way it achieves this is through **modularity**:

```
$ tree src -L 1
src
├── bar
├── config
├── core
├── main.zig
├── test
├── tiling
└── window
```

### Systems

Only `core/`, `window/` and `config/` systems are necessary for hana to boot.

hana's core system is the loop that turns X events and input into changes to the window/workspace model, then updates X11 to match, sending only what differs. Core never imports an optional system by name. It reaches them through generated registries and the contracts in `core/architecture/`, so with all of them removed, hana still builds and runs as a floating-only window manager. 

The window and config systems, being pretty self-explanatory, handle the core of window logic and user configuration. <!-- maybe expand some more? -->

### Sub-systems

Sub-systems (systems that aren't required for hana to boot) are segmented into sub-directories, e.g. the bar:

```
$ tree bar -L 1
bar
├── bar.zig
├── core
├── engine
└── modules
```

Sub-systems generally follow this structure:

- `<system>/<system>.zig` acts as a central coordinator for its system.
- `core/` contains internal system infrastructure (e.g. contract, config fragment, ...).
- `engine/` contains the main logic for the system.
- `modules/` contains all pluggable extensions of the system, optional to it (aka. removable).

### Modules

Modules interact with the system's engine through its contract, so removing one leaves no trace in the code. Every tiling layout, bar segment, and windowing feature is its own codefile(s). This also means that deleting a sub-system's directory takes all of its modules with it.

### Build

On comptime, `build.zig` connects every codefile, so that any one can import any other by name.

Files in a system's `core/` and `modules/` are scoped to that system: `src/bar/core/config.zig` becomes `bar.config`, and `src/bar/modules/workspaces.zig` becomes `bar.workspaces`. The same natural filename can therefore repeat across systems (`window/modules/workspaces.zig` is `window.workspaces`), while a collision inside one system still stops the build. Files under `engine/` keep their bare names.

A module unit under `modules/` exports `pub const module` for a single contract entry (layouts, window features, segments). A package directory (`slider/`, `systatus/`, `title/`, `prompt/`) instead has a core file exporting `pub const Binding` and optional sibling addons exporting `pub const sub`. Multi-segment packages (`slider/`, `systatus/`) export `pub const segments` built from their bindings; single-segment packages (`title/`, `prompt/`) export `pub const module` and attach their addons through `Binding`.

One source walk also generates:

- `<system>_modules` (and `<core>_subs`), the sorted registry of every declared module/sub; engines loop over it and never name a module file.
- `composed`, the config struct: the core config plus every discovered config fragment (`bar.config`, `tiling.config`, module fragments such as `window.workspaces_config`).
- `layout_provider`, the tiling adapter, or an inert one when `tiling/` is gone, which leaves hana floating-only.
- `has_*` flags (`has_bar`, `has_tiling`, ...), derived from the same walk, so they never disagree with the files.

Contracts are plain structs of optional hooks; there is no metadata catalog or hand-maintained family list. Pure layers (`model`, `config`, `tiling`, `layout_port`, `masks`, `pure/`) receive a restricted import set, and every other source module gets the flat production import graph.

The only thing the build won't let you delete is the last windowing paradigm: at least one of `tiling/` or `window/modules/floating.zig` must stay.

A removal takes effect on the next compile, and in a running hana on the next binary hot-reload.

---

## Config

hana's config is TOML-like, read by hana's own parser. On top of TOML it adds `include`, `{...}` glob expansion in bindings, and placeholder substitution.

Only `config.toml` loads on its own, and it pulls in the rest with `include`:

```
$ tree config -I README.md
config
├── binds.toml
├── config.toml
├── fallback.toml
└── themes
    └── akai.toml
```

- `config.toml` is the entry file: behavior, bar, window rules, and the `include` list.
- `binds.toml` holds keybindings.
- `themes/` holds palettes. Switching theme means changing one `include`.
- `fallback.toml` is the built-in default, compiled into the binary and used when no config is found.

How the files are split is up to you. Any `.toml` that `config.toml` doesn't include is ignored.

Config follows the build, like the code does. Each optional system ships its own config fragment in its `core/`, and the binary only parses the sections of the systems compiled into it. A `[tiling]` section in a build without tiling is warned about and ignored, so deleting a system never breaks a config that still mentions it.

On reload, hana swaps the new config in all at once and rebuilds what reads it. If loading fails, the old config stays.

### Discovery

hana looks for its config in this order, and uses the first one that loads:

1. `$XDG_CONFIG_HOME/hana/` (`~/.config/hana/` by default)
2. `./config/`
3. `$XDG_CONFIG_HOME/hana/config.toml`
4. `./config.toml`
5. the embedded fallback

A directory loads its `config.toml` plus that file's `include`s. A single-file location loads that file plus its `include`s.

### Checking

`hana --check-config` loads a config the way hana does (entry file, includes, merge) and exits non-zero on any diagnostic. It needs no display.

It needs a Debug build, or a release built with `-Dconfig-warn`. A plain `zig build` compiles the diagnostics out, so there it exits with 2 instead of reporting a clean config.

`hana --dump-config-schema` prints every config knob as JSON. It needs no config or display, and works in every build, which makes it useful for docs and editor tooling.

> For every section and value format (percent vs pixels, color spellings), see [`config/README.md`](config/README.md).

---

# Installation

```sh
zig build
zig build run   # or launch zig-out/bin/hana from your X startup file
```

<details>
<summary><i>Dependencies</i></summary>
<br>

- Linux
- Zig 0.17.1
- An X11 server (e.g. Xorg)
- libxcb, with its randr and XKB extensions
- xcb-util-cursor (custom cursor)
- xcb-util-keysyms (keycode to keysym conversion)
- xkbcommon + xkbcommon-x11 (keyboard input)
- cairo + pango/pangocairo (bar rendering)

Every library is linked unconditionally, so their development headers are required even if you remove the system that uses them (the bar, for example). Conditional linking is still a TO-DO.
</details>

## Extras

Some optional features:

- **Brightness** writes go straight to the sysfs node. If it's root-only, hana falls back to a throttled `brightnessctl`. To make every write native, install [`contrib/udev/90-hana-backlight.rules`](contrib/udev/90-hana-backlight.rules) and add your user to the `video` group.
- **Volume** tries `pactl` (PulseAudio/PipeWire), then `amixer` (alsa-utils), then a native ALSA backend with no dependencies. Neither frontend is required: the native backend works on pure-ALSA machines.

---

# Features

<details>
<summary><i>Click here for the full feature list.</i></summary>
<br>

**Window management**

- Tiling and floating are both optional; at least one must stay
- Tiling layouts: master-stack, monocle, grid, fibonacci, scroll, leaf (some have variants)
- Per-window tiling/floating, toggleable and set by window rules
- Fullscreen and minimize, with LIFO/FIFO restore order
- Workspaces: window tags, multi-workspace tagging, pinning, all-view mode with its own tiling layout
- Per-workspace layouts, or one global layout
- Per-program window rules: send a class to a workspace, or admit it as floating
- Per-workspace config and rules (`[workspace.rules.N]` tables)
- Master-stack controls: count, side, width, swap, stack growth
- Hover focus (focus follows the pointer)
- Drag-and-drop floating placement, with smooth refresh-paced dragging and edge snapping

**Customization**

- Config split across files, joined automatically
- Config and binary hot-reload, in place: no X session restart
- Swappable themes (palette files in `config/themes/`)
- Advanced bindings: `{...}` glob expansion, key ranges, multi-action arrays, mouse bindings, placeholder substitution
- Optional key auto-repeat (`[core] key_repeat`)
- Scaling across resolutions (DPI and resolution detection)
- Drop-in module templates

**Bar**

- Optional, replaceable, removable
- Top/bottom position and visibility toggles
- Widgets: workspaces, title, layout/variant indicators, clock, system status, volume and brightness drag-sliders
- Title carousel: scrolls long titles, paced to the monitor's refresh rate
- Inline command prompt with completion, history, and optional vim-modal motions

**Session and system**

- EWMH/ICCCM (window class, `_NET_WM_PID`, fullscreen hints)
- EWMH struts/work area, so docks and panels can reserve screen edges
- Windows persist across a clean re-exec (`reload_hana`); a normal restart starts fresh
- Signals: SIGUSR1 re-execs the binary, SIGUSR2 dumps a backtrace (alternate stack)
- Refresh-rate detection via RandR (for carousel timing; available to modules)
</details>

## Limitations

- One screen for now. Multi-monitor is a struts-only interim: hana doesn't lay windows out across outputs yet.
- Drag pacing follows the detected refresh rate and a timer. There's no vsync/vblank integration.

---

# Architecture

<img alt="hana's architecture; onion 3-layer diagram" src="https://github.com/user-attachments/assets/54937208-8dd1-4525-b8f1-1cc00996fde0" />

## Layers

hana has three layers, from the inside out:

1. **Model:** the window/workspace state (which windows exist, where they are, which workspace they're on, how it's arranged). It has no X11 code.
2. **Logic:** window admission, focus, workspaces, tiling and rendering. They decide what should change.
3. **Wire:** sends those decisions to X11 as requests.

The tree isn't a strict import stack (core and window import each other), so the layers are enforced by policy:

- X11 changes go through `reconcile`.
- `model`, `tiling` and `config` never import xcb.
- Any wire traffic left outside `reconcile` is allowlisted in `dev/scripts/check-layers.sh`.

## State

All window state lives in `src/core/model.zig`. Writes to `tiled_order` (which keeps each tiled window on exactly one workspace) go through its write API, plus the few callers that move a window between workspaces. That keeps state consistent however many modules are plugged in.

## Workspaces

Workspaces are tags: a window can be on several, or pinned to all. EWMH pagers can switch workspaces and move windows, but EWMH's all-desktops request is ignored, since tags don't map to it. Per-program and per-workspace rules decide how new windows arrive (see [Config](#config)).

All-view tiles every visible window together on one screen. It owns its tiling configuration: the layout is seeded once from the workspace where the view is first entered, then kept across toggles, so switching workspaces while the view is closed does not change it. Layout keys pressed while the view is shown change the view, not the workspace underneath.

---

# Development

## Dev loop

```sh
# format
zig fmt --check .
# type-check + layer guards, no codegen
zig build check -Doptimize=Debug
# tests, on an isolated Xvfb
dev/scripts/xtest.sh zig build test -Doptimize=Debug
# release binary (ReleaseFast)
zig build
# release that keeps config warnings (~+145 KB)
zig build -Dconfig-warn

# fmt, doc paths, check, tests, deletion matrix
dev/scripts/check-before-commit.sh --all
# every path in the docs still exists (also CI)
dev/scripts/check-doc-paths.sh
```

Build options:

- `-Doptimize=Debug|ReleaseSafe|ReleaseFast|ReleaseSmall` (default: `ReleaseFast`)
- `-Dconfig-warn` keeps config warnings in a release build
- `-Dbench` runs the benchmark loops at full count
- `-Dprofile-key` logs key-dispatch latency
- `-Dstrict-grabs=false` skips grab-depth invariant checks
- `-Dtest-filter=<stem>` runs a single `*_test` file

## Tests

Unit tests are grouped by area under `src/test/`. Run them through `dev/scripts/xtest.sh`, which starts an isolated Xvfb and sets `HANA_REQUIRE_X=1` so display-gated tests run. Benchmarks run with `zig build bench -Dbench=true`, and the fuzz target is in `src/test/fuzz/`.

`zig build check-modularity` builds the feature-deletion matrix: copies of the tree with each optional part deleted, each of which must still build.

### Harness

End-to-end scenarios drive a real hana on a throwaway X server, so your session is never touched:

```sh
cd dev/harness
# run a scenario against its recorded golden
BUILD_DEBUG=1 ./run-scenario.sh --compare S01-spawn-tiled
# re-record after an intended change
BUILD_DEBUG=1 ./run-scenario.sh --golden S01-spawn-tiled
```

- `--compare` is a semantic diff (geometry, EWMH properties, state-dump assertions).
- `--compare-raw` diffs the normalized artifacts byte for byte.
- `--keep` leaves the server up for debugging.
- Naming several scenarios runs them in sequence.

Scenarios live in `dev/harness/scenarios/`. Log-based assertions read info/debug lines that release builds drop, hence `BUILD_DEBUG=1`, which builds a Debug binary first.

## Extending hana

Drop-in templates live in [`contrib/plugin-template/`](contrib/plugin-template/):

- `layout.zig`: a tiling layout
- `provider.zig`: a window module
- `segment.zig`: a bar segment
- `readout.zig`, `control.zig`: systatus and slider segments
- `config-fragment.zig`: a module's config
- `title-addon.zig`, `prompt-addon.zig`: bar extensions

Copy one into the matching `src/**/modules/` directory and edit the TODOs. Templates are reference examples; the build does not compile them.

For details on the bar's internals, see [`src/bar/README.md`](src/bar/README.md).

---

# License

hana is free software: you can redistribute it and/or modify it under the
terms of the GNU General Public License as published by the Free Software
Foundation, version 2 of the License only (GPL-2.0-only).

This program is distributed in the hope that it will be useful, but WITHOUT
ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
FOR A PARTICULAR PURPOSE. See the [`LICENSE`](LICENSE) file for the full text
of the GNU General Public License, version 2.

---

<div align="center">

</> w/ <3 @ [akai_hana](https://github.com/akai-hana)

</div>
