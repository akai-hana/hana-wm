#!/usr/bin/env python3
"""Fail when a config knob target is declared and parsed but never read.

A target counts as read when its identifier appears outside its own field
declaration, knob table, and ownership table in production sources (test
files and comments excluded). Optional-module readers are excused via the
fragment's `knob_reader_modules` table when the owning module is absent.
"""

from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent.parent
SRC = ROOT / "src"

IDENT_RE = re.compile(r"[A-Za-z_]\w*")
WORD_RE = re.compile(r"\b([A-Za-z_]\w*)\b")
FIELD_RE = re.compile(r"^[ \t]+([A-Za-z_]\w*):")
QUOTED_RE = re.compile(r'"([^"\n]*)"')


def strip_comments(src: str) -> str:
    """Blank comments while keeping strings and newlines intact."""
    out = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            if j == -1:
                j = n
            out.append(" " * (j - i))
            i = j
        elif c == "/" and i + 1 < n and src[i + 1] == "*":
            j = src.find("*/", i + 2)
            end = n if j == -1 else j + 2
            out.append("".join("\n" if ch == "\n" else " " for ch in src[i:end]))
            i = end
        elif c in ('"', "'"):
            j = i + 1
            while j < n:
                if src[j] == "\\":
                    j += 2
                    continue
                if src[j] == c:
                    j += 1
                    break
                if src[j] == "\n":
                    break
                j += 1
            out.append(src[i:j])
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def module_name(rel: Path) -> str:
    stem = rel.stem
    parts = rel.parts
    if "modules" in parts:
        at = parts.index("modules")
        system = parts[at - 1] if at > 1 else ""
        if system and system not in ("core", "config", "test"):
            return stem if stem == system else f"{system}.{stem}"
    if len(parts) >= 2 and parts[-2] == "core":
        system = parts[-3] if len(parts) >= 3 else ""
        if system and system not in ("core", "config", "test"):
            return stem if stem == system else f"{system}.{stem}"
    return stem


def table_span(src: str, marker: str):
    start = src.find(marker)
    if start == -1:
        return None
    pos = start
    while pos < len(src):
        nl = src.find("\n", pos)
        if nl == -1:
            nl = len(src)
        line = src[pos:nl].strip()
        if line == "};":
            return (start, nl)
        pos = nl + 1
    return None


def word_count(text: str, word: str) -> int:
    return len(re.findall(rf"(?<![A-Za-z0-9_]){re.escape(word)}(?![A-Za-z0-9_])", text))


def config_fragments():
    for p in sorted(SRC.rglob("*.zig")):
        rel = p.relative_to(ROOT)
        name = module_name(rel)
        if not (p.stem.endswith("_config") or name.endswith(".config")):
            continue
        if name in ("composed", "core_config", "model_config"):
            continue
        if p.stem in ("core_config", "model_config"):
            continue
        yield p, rel, name


def check_fragment(frag: Path, frag_rel: Path, src: str, sources, comments, module_names):
    knobs_span = table_span(src, "pub const knobs")
    if knobs_span is None:
        return []
    own_span = table_span(src, "pub const knob_reader_modules")

    ranges = [knobs_span]
    if own_span is not None:
        ranges.append(own_span)
    outside = []
    pos = 0
    for a, b in sorted(ranges):
        outside.append(src[pos:a])
        pos = max(pos, b)
    outside.append(src[pos:])
    outside_src = "".join(outside)
    outside_code = strip_comments(outside_src)

    fields = set()
    for line in outside_src.splitlines():
        if not line or line[0] not in " \t":
            continue
        trimmed = line.strip()
        if trimmed.startswith("//") or trimmed.startswith("/*"):
            continue
        m = FIELD_RE.match(line)
        if m:
            fields.add(m.group(1))

    pending = []
    seen = set()
    knobs = src[knobs_span[0]:knobs_span[1]]
    for s in QUOTED_RE.findall(knobs):
        if s not in fields or s in seen:
            continue
        seen.add(s)
        if word_count(outside_code, s) < 2:
            pending.append(s)
    if not pending:
        return []

    for other_rel, other_code in sources:
        if other_rel == frag_rel:
            continue
        if other_rel.parts[:2] == ("src", "test"):
            continue
        pending = [w for w in pending if word_count(other_code, w) == 0]
        if not pending:
            return []

    owned = {}
    if own_span is not None:
        targets = set(QUOTED_RE.findall(knobs))
        for line in src[own_span[0]:own_span[1]].splitlines():
            trimmed = line.strip()
            if not trimmed or trimmed.startswith("//"):
                continue
            pair = QUOTED_RE.findall(line)
            if len(pair) < 2:
                continue
            target, stem = pair[0], pair[1]
            if target not in targets:
                raise SystemExit(
                    f"Error: {frag_rel}: knob_reader_modules names '{target}', which is not a\n"
                    "  target of this fragment's knobs table. Fix the entry or the\n"
                    "  target; a stale entry would excuse a knob that is now dead."
                )
            owned[target] = stem

    remaining = []
    for word in pending:
        owner = owned.get(word)
        if owner is not None and owner not in module_names:
            continue
        remaining.append(word)
    return remaining


def main():
    all_files = sorted(p for p in SRC.rglob("*.zig"))
    sources = []
    comments = {}
    module_names = set()
    for p in all_files:
        rel = p.relative_to(ROOT)
        module_names.add(module_name(rel))
        module_names.add(p.stem)
        if rel.parts[:2] == ("src", "test"):
            continue
        src = p.read_text(encoding="utf-8")
        code = strip_comments(src)
        sources.append((rel, code))
        comments[rel] = src

    has_bar = all(stem in module_names for stem in ("bar", "drawing", "win", "segment"))
    failed = False
    for frag, rel, name in config_fragments():
        if not has_bar and name == "bar.config":
            continue
        remaining = check_fragment(frag, rel, comments[rel], sources, comments, module_names)
        if remaining:
            failed = True
            names = "".join(f"{w} " for w in remaining)
            print(
                f"Error: config knob target(s) parsed but never read: {names}\n"
                "  Each name appears only as its field declaration and knob-table entry,\n"
                "  so the user's setting is silently dropped. Add a reader or delete the\n"
                f"  knob (fragment: {rel}).",
                file=sys.stderr,
            )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
