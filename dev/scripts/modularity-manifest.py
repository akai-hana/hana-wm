#!/usr/bin/env python3
"""Print the TSV scenario manifest consumed by check-modularity.sh.

Rows describe deletable source files discovered from the tree itself, so a
new layout or bar segment is picked up without editing the script.
"""

from pathlib import Path
import re

ROOT = Path(__file__).resolve().parent.parent.parent
SRC = ROOT / "src"

PUB_MODULE_RE = re.compile(r"^\s*pub\s+const\s+module\b")
PUB_SUB_RE = re.compile(r"^\s*pub\s+const\s+sub\b")
PUB_SUBS_RE = re.compile(r"^\s*pub\s+const\s+subs\b")
SEGMENT_FOR_RE = re.compile(r"^\s*pub\s+fn\s+segmentFor\b")


def code_lines(path):
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.lstrip().startswith("//"):
            continue
        yield line


def has_match(path, pattern):
    return any(pattern.match(line) for line in code_lines(path))


def rel(path):
    return path.relative_to(ROOT).as_posix()


def layout_rels():
    return sorted(
        rel(p)
        for p in (SRC / "tiling" / "modules").glob("*.zig")
        if has_match(p, PUB_MODULE_RE)
    )


def bar_segment_rels():
    rels = []
    modules_dir = SRC / "bar" / "modules"
    if not modules_dir.is_dir():
        return rels

    for p in modules_dir.rglob("*.zig"):
        if has_match(p, PUB_MODULE_RE):
            rels.append(rel(p))

    for core in modules_dir.glob("*/*.zig"):
        if core.stem != core.parent.name:
            continue
        if not (has_match(core, PUB_SUBS_RE) and has_match(core, SEGMENT_FOR_RE)):
            continue
        for sib in core.parent.glob("*.zig"):
            if sib == core:
                continue
            if has_match(sib, PUB_SUB_RE):
                rels.append(rel(sib))

    return sorted(set(rels))


def group_rels():
    groups = []
    modules_dir = SRC / "bar" / "modules"
    if modules_dir.is_dir():
        for child in modules_dir.iterdir():
            if child.is_dir() and any(child.rglob("*.zig")):
                groups.append(rel(child))
    for extra in (SRC / "bar" / "engine" / "render", SRC / "bar" / "engine" / "wire"):
        if extra.is_dir():
            groups.append(rel(extra))
    return sorted(groups)


def main():
    layouts = layout_rels()
    segments = bar_segment_rels()
    rows = []
    for r in layouts:
        rows.append(f"layout\t{Path(r).stem}\t{r}")
    rows.append("all_tiling\t-\t" + "".join(f"{r} " for r in layouts))
    for r in segments:
        rows.append(f"bar_segment\t{Path(r).stem}\t{r}")
    rows.append("all_segments\t-\t" + "".join(f"{r} " for r in segments))
    for g in group_rels():
        rows.append(f"group\t{g}\t{g}")
    rows.append("orphan\tfloating_config\tsrc/window/modules/floating_config.zig")
    print("\n".join(rows))


if __name__ == "__main__":
    main()
