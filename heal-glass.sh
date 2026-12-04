#!/usr/bin/env bash
# Nothing Liquid: keeps the glass plugin built for the Hyprland that runs.
#
# The plugin is bound to the exact Hyprland build it was compiled against and to
# the libraries it links. A system update can change either without changing
# Hyprland's version number: on 2026-12-04 Arch rebuilt Hyprland 0.57.2 against
# hyprgraphics 0.7, the plugin's libhyprgraphics.so.5 was gone, and after the
# next login there was no glass anywhere.
#
# Run at every Hyprland start (liquidglass.lua). When the installed plugin was
# built for another Hyprland, or one of its libraries is missing, it rebuilds it
# from the folder install.sh last ran from, swaps it in and loads it, saying so
# in a notification (about a minute). Otherwise it is done in a few ms.
#
#   heal-glass.sh                 check, and rebuild if needed (inside Hyprland)
#   heal-glass.sh --fingerprint   print what the plugin has to be built for
set -uo pipefail

DIR="$HOME/.local/lib/nothing-liquid"
SO="$DIR/hyprglass.so"
STAMP="$DIR/hyprglass.built-for"   # the fingerprint the installed plugin was built for
SOURCE="$DIR/source"               # the nothing-liquid folder install.sh ran from
LOG="${XDG_CACHE_HOME:-$HOME/.cache}/nothing-liquid/glass-rebuild.log"

# The Hyprland binary itself, not only its version: a rebuild of the same version
# against other libraries changes it too
fingerprint() {
    local bin
    bin="$(readlink -f "$(command -v Hyprland 2>/dev/null)" 2>/dev/null)"
    [[ -n "$bin" && -f "$bin" ]] || return 1
    printf '%s %s\n' "$(Hyprland --version 2>/dev/null | sed -n 's/^Hyprland \([^ ]*\).*/\1/p' | head -1)" \
        "$(sha256sum "$bin" | cut -d' ' -f1)"
}

missing_libs() { ldd "$1" 2>/dev/null | grep -q 'not found'; }

if [[ "${1:-}" == --fingerprint ]]; then
    fingerprint
    exit
fi

[[ -f "$SO" ]] || exit 0                  # the glass isn't installed
want="$(fingerprint)" || exit 0
if [[ "$(cat "$STAMP" 2>/dev/null)" == "$want" ]] && ! missing_libs "$SO"; then
    exit 0
fi

# One rebuild at a time (a config reload during the build must not start another)
exec 9>"$DIR/.heal.lock"
flock -n 9 || exit 0

# The shell shows notifications, and at login it may still be starting (slower
# than the build, on a slow disk)
wait_for_notifications() {
    for _ in $(seq 1 180); do
        busctl --user status org.freedesktop.Notifications >/dev/null 2>&1 && return
        sleep 0.5
    done
}
notify() {
    wait_for_notifications
    notify-send -a "Nothing Liquid" -i preferences-desktop-theme "$@" 2>/dev/null || true
}

src="$(cat "$SOURCE" 2>/dev/null)"
if [[ -z "$src" || ! -f "$src/hyprglass/Makefile" ]]; then
    notify "The glass is off" "Hyprland was updated and the glass plugin has to be rebuilt for it, but its source isn't at ${src:-(unknown)}. Run ./install.sh in your nothing-liquid folder."
    exit 1
fi
if ! command -v make >/dev/null || [[ ! -d /usr/include/hyprland ]]; then
    notify "The glass is off" "Hyprland was updated and the glass plugin has to be rebuilt, which needs make, a C++ compiler and Hyprland's headers."
    exit 1
fi

# Said once the shell can show it, unless the build is done by then
touch "$DIR/.rebuilding"
{
    wait_for_notifications
    [[ -e "$DIR/.rebuilding" ]] && notify "Rebuilding the glass" "Hyprland was updated, so the glass plugin is being rebuilt for it. It comes back in about a minute."
} &

mkdir -p "$(dirname "$LOG")"
{
    echo "== $(date '+%F %T') rebuilding for: $want (was: $(cat "$STAMP" 2>/dev/null || echo none))"
    missing_libs "$SO" && ldd "$SO" | grep 'not found'
} >"$LOG"
# In the background of a login: below the desktop starting up
if nice -n 10 make -C "$src/hyprglass" clean >>"$LOG" 2>&1 &&
    nice -n 10 make -C "$src/hyprglass" -j"$(nproc)" >>"$LOG" 2>&1 &&
    ! missing_libs "$src/hyprglass/hyprglass.so" &&
    strip --strip-debug -o "$SO.new" "$src/hyprglass/hyprglass.so" &&
    mv -f "$SO.new" "$SO"; then   # a rename, never an overwrite: Hyprland may have the old one mapped
    rm -f "$DIR/.rebuilding"
    echo "$want" >"$STAMP"
    echo "$want" >"$src/.hyprglass-built-for" 2>/dev/null || true   # install.sh's own record
else
    rm -f "$SO.new" "$DIR/.rebuilding"
    wait
    notify -u critical "The glass couldn't be rebuilt" "Details: $LOG. Run ./install.sh in $src."
    exit 1
fi

# Load it: swap a build that did load, else load it fresh
if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
    loaded() { hyprctl plugin list 2>/dev/null | grep -q '^Plugin hyprglass'; }
    if loaded; then
        hyprctl plugin unload "$SO" >/dev/null 2>&1 || true
        hyprctl plugin load "$SO" >/dev/null 2>&1 || true
    fi
    hyprctl reload >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5; do loaded && break; sleep 0.4; done
    loaded || hyprctl plugin load "$SO" >/dev/null 2>&1 || true
    loaded && echo "== loaded" >>"$LOG"
fi
wait
notify "The glass is back" "Rebuilt for the updated Hyprland."
