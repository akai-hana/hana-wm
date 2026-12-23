#!/usr/bin/env bash
# Guard the remaining layer policy: raw X11 wire mutations stay behind the
# reconcile/sink boundary. Pure-layer imports are enforced by build wiring.
set -uo pipefail
cd "$(dirname "$0")/../.."
fail=0

check() {
    local pat="$1" label="$2" allowed="$3" line file content trimmed path
    # Validate literal *.zig paths in the allowlist so removed files fail loudly.
    while IFS= read -r path; do
        [ -e "$path" ] || {
            printf 'check-layers: STALE ALLOWLIST PATH: %s (%s)\n' "$path" "$label" >&2
            fail=1
        }
    done < <(grep -oE 'src/[A-Za-z0-9_./-]+\.zig' <<<"$allowed")
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        file=${line%%:*}
        content=${line#*:}; content=${content#*:}
        trimmed=${content#"${content%%[![:space:]]*}"}
        case "$trimmed" in //*) continue ;; esac
        [[ "$file" =~ $allowed ]] && continue
        printf 'check-layers: VIOLATION: %s (%s)\n%s\n' "$file" "$label" "$line" >&2
        fail=1
    done < <(grep -rnE "$pat" src/ --include='*.zig' || true)
}

check \
    'xcb_configure_window|XCB_CONFIG_WINDOW_|xcb_map_window|xcb_unmap_window|xcb_destroy_window|xcb_circulate_window|XCB_CIRCULATE_WINDOW|xcb_set_input_focus|xcb_change_window_attributes|xcb_change_property|xcb_send_event|xcb_flush|xcb_xkb_per_client_flags|xcb_get_extension_data|raiseWindow' \
    'wire mutation outside reconcile/sink' \
    '^(src/core/x11/(requests|sink|reconcile)\.zig|src/test/.*|src/bar/(bar|engine/wire/win|modules/prompt/prompt)\.zig|src/core/(display/hz|input/(cursor|keybinds|mouse|xkb)|loop/events)\.zig|src/window/(engine/(admission|protocol/(client_events|focus|icccm))|modules/borders)\.zig)$'

check \
    'xcb\.xcb_grab_server|requests\.grabServer' \
    'server grab outside src/core/x11/' \
    '^(src/core/x11/|src/test/.*)'

if [ "$fail" -eq 0 ]; then echo "check-layers: all layer rules pass"; fi
exit "$fail"
