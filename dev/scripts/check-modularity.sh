#!/usr/bin/env bash
# Delete optional modules/subsystems in temporary copies and type-check each tree.
set -uo pipefail
cd "$(dirname "$0")/../.."

TMP=/tmp/hana-modularity-test
PATTERN=""
VERBOSE=0
while [ $# -gt 0 ]; do
    case "$1" in
        -p|--pattern) PATTERN="$2"; shift 2 ;;
        -v|--verbose) VERBOSE=1; shift ;;
        --clean) rm -rf "$TMP"; exit 0 ;;
        *) echo "usage: $0 [-p pattern] [-v] [--clean]" >&2; exit 1 ;;
    esac
done

mkdir -p "$TMP"
declare -a NAMES=() EXPECT_FAIL=() PATHS=()
add() { NAMES+=("$1"); EXPECT_FAIL+=(0); PATHS+=("$2"); }
add_fail() { NAMES+=("$1"); EXPECT_FAIL+=(1); PATHS+=("$2"); }

# Composites and intentionally invalid trees.
add "bar" "src/bar"
add "tiling" "src/tiling"
add "floating" "src/window/modules/floating.zig src/window/modules/floating_config.zig"
add "vim" "src/bar/modules/prompt/vim.zig"
add "bar+tiling" "src/bar src/tiling"
add "bar+floating" "src/bar src/window/modules/floating.zig src/window/modules/floating_config.zig"
add "window-behaviors" "src/window/modules/borders.zig src/window/modules/fullscreen.zig src/window/modules/minimize.zig src/window/modules/workspaces.zig src/window/modules/workspaces_config.zig"
add "systatus package" "src/bar/modules/systatus"
add "slider package" "src/bar/modules/slider"
add_fail "both-paradigms-removed" "src/tiling src/window/modules/floating.zig src/window/modules/floating_config.zig"
add_fail "orphan-config-fragment" "src/window/modules/floating_config.zig"

# Every discovered module/component file, plus all-of-them scenarios.
tiling=""
for f in src/tiling/modules/*.zig; do
    grep -qE '^[[:space:]]*pub[[:space:]]+const[[:space:]]+(module|modules)\b' "$f" || continue
    add "tiling-$(basename "$f" .zig)" "$f"
    tiling+="$f "
done
[ -n "$tiling" ] && add "tiling-all-modules" "${tiling% }"

bar=""
while IFS= read -r f; do
    grep -qE '^[[:space:]]*pub[[:space:]]+const[[:space:]]+(module|modules|sub)\b' "$f" || continue
    add "bar-$(echo "${f#src/bar/modules/}" | tr '/.' '--')" "$f"
    bar+="$f "
done < <(find src/bar/modules -name '*.zig' | sort)
[ -n "$bar" ] && add "bar-all-modules" "${bar% }"

for f in src/window/modules/*.zig; do
    grep -qE '^[[:space:]]*pub[[:space:]]+const[[:space:]]+module\b' "$f" || continue
    paths="$f"
    cfg="${f%.zig}_config.zig"
    [ -f "$cfg" ] && paths+=" $cfg"
    add "window-$(basename "$f" .zig)" "$paths"
done

pass=0 fail=0 skip=0
for i in "${!NAMES[@]}"; do
    name=${NAMES[$i]}
    if [ -n "$PATTERN" ] && [[ "$name" != *"$PATTERN"* ]]; then skip=$((skip + 1)); continue; fi
    dest="$TMP/$name"
    mkdir -p "$dest"
    # Clear excluded destination build caches too so newly added source files are rediscovered.
    rsync -a --delete --delete-excluded --exclude='.git/' --exclude='.zig-cache/' --exclude='zig-out/' --exclude='.opencode/' ./ "$dest/"
    for p in ${PATHS[$i]}; do
        if [ ! -e "$dest/$p" ]; then echo "stale scenario path: $p ($name)" >&2; fail=$((fail + 1)); continue 2; fi
        rm -rf "$dest/$p"
    done
    log="$TMP/$name.log"
    if (cd "$dest" && zig build check -Doptimize=Debug >"$log" 2>&1); then ok=1; else ok=0; fi
    if [ "${EXPECT_FAIL[$i]}" -eq 1 ]; then
        if [ "$ok" -eq 0 ]; then echo "PASS $name (rejected)"; pass=$((pass + 1));
        else echo "FAIL $name (should reject)"; fail=$((fail + 1)); fi
    elif [ "$ok" -eq 1 ]; then
        echo "PASS $name"; pass=$((pass + 1))
    else
        echo "FAIL $name"; fail=$((fail + 1))
        [ "$VERBOSE" -eq 1 ] && cat "$log" || tail -20 "$log" | sed 's/^/  /'
    fi
done
echo "check-modularity: $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
