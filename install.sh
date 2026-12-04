#!/usr/bin/env bash
# Nothing Liquid — install onto an existing end-4 (illogical-impulse) setup.
#
#   ./install.sh            apply (backs up everything it replaces)
#   ./install.sh --dry-run  show what would change, change nothing
#   ./install.sh --quickshell  also build and install the Quickshell this shell is
#                            made for, when yours is another build (see 1b below)
#
# What it does:
#   1. builds the glass plugin (hyprglass fork, branch nothing-liquid) if needed, against
#      your Hyprland's headers, and
#      installs a stripped copy (~1 MB) to ~/.local/lib/nothing-liquid/hyprglass.so
#   2. copies the files the dots fork changes into ~/.config (and removes the ones
#      it removes), refusing to touch any file you have edited yourself (unless
#      --force). Running it again updates an earlier install.
#   3. turns on appearance.liquidGlass in ~/.config/illogical-impulse/config.json
#      (starting that file if the shell hasn't written one yet)
#   4. inside Hyprland: swaps in the new plugin, reloads Hyprland, restarts the
#      shell and has kitty re-read its config. Run from another desktop, it
#      leaves that desktop alone: the glass is there at the next Hyprland login
# Your files as they were before the first install are kept in
# ~/.local/share/nothing-liquid/original. Undo with ./uninstall.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOTS="$ROOT/dots"
PLUGIN_SRC="$ROOT/hyprglass"
# What to install: the dots fork's checked-out commit, or another ref named in
# that repo's own git config (e.g. a branch with your personal tweaks on top):
#   git -C dots config nothing-liquid.installRef my-branch
REF="${NL_REF:-$(git -C "$DOTS" config --get nothing-liquid.installRef 2>/dev/null || echo HEAD)}"
# The fork point: the end-4 commit just before the fork's first commit.
FIRST="$(git -C "$DOTS" log --reverse --format=%H --grep='^ii: add appearance.liquidGlass' "$REF" | head -1)"
[[ -n "$FIRST" ]] || { echo "dots/ is not the nothing-liquid fork (no 'ii: add appearance.liquidGlass' commit in $REF)"; exit 1; }
BASE_COMMIT="$(git -C "$DOTS" rev-parse "$FIRST^")"
STAMP="$(date +%Y%m%d-%H%M%S)"
STATE="$HOME/.local/share/nothing-liquid"
BACKUP="$STATE/backup-$STAMP"   # this run's backup
ORIG="$STATE/original"          # before the first install; what uninstall puts back
SO="$HOME/.local/lib/nothing-liquid/hyprglass.so"
DRY=0; FORCE=0; QSBUILD=0
for a in "$@"; do case "$a" in --dry-run) DRY=1 ;; --force) FORCE=1 ;; --quickshell) QSBUILD=1 ;; *) echo "unknown option $a"; exit 2 ;; esac; done

say()  { printf '\033[1m·\033[0m %s\n' "$*"; }
warn() { printf '\033[31m·\033[0m %s\n' "$*"; }
run()  { if ((DRY)); then echo "  would: $*"; else "$@"; fi; }

# ── 0. sanity ────────────────────────────────────────────────────────────────
have="$(Hyprland --version 2>/dev/null | sed -n 's/^Hyprland \([0-9.]*\).*/\1/p' | head -1)"
case "$have" in
  0.57.*) ;;
  *) warn "this targets Hyprland 0.57.x (its Lua config and plugin API); found '${have:-none}'"
     ((FORCE)) || exit 1 ;;
esac
command -v make >/dev/null && [[ -d /usr/include/hyprland ]] || {
  warn "building the plugin needs make, a C++ compiler and Hyprland's headers (/usr/include/hyprland)"; exit 1; }

# ── 1. plugin ────────────────────────────────────────────────────────────────
# Rebuilt from scratch whenever Hyprland changes (the plugin is ABI-bound to it):
# any rebuild of the binary, not only a new version (heal-glass.sh --fingerprint),
# or when a library it links is gone. Incrementally when its sources change.
BUILT_FOR="$ROOT/.hyprglass-built-for"
FINGERPRINT="$("$ROOT/heal-glass.sh" --fingerprint)"
if [[ "$(cat "$BUILT_FOR" 2>/dev/null)" != "$FINGERPRINT" ]] ||
   { [[ -f "$PLUGIN_SRC/hyprglass.so" ]] && ldd "$PLUGIN_SRC/hyprglass.so" 2>/dev/null | grep -q 'not found'; }; then
  say "building the glass plugin for Hyprland $have"
  run make -C "$PLUGIN_SRC" clean >/dev/null
  run make -C "$PLUGIN_SRC" -j"$(nproc)"
  ((DRY)) || echo "$FINGERPRINT" > "$BUILT_FOR"
elif [[ ! -f "$PLUGIN_SRC/hyprglass.so" || -n "$(find "$PLUGIN_SRC/src" -newer "$PLUGIN_SRC/hyprglass.so" -print -quit)" ]]; then
  say "building the glass plugin"
  run make -C "$PLUGIN_SRC" -j"$(nproc)"
fi
say "installing plugin -> ~/.local/lib/nothing-liquid/hyprglass.so"
run mkdir -p "$HOME/.local/lib/nothing-liquid"
run strip --strip-debug -o "$SO.new" "$PLUGIN_SRC/hyprglass.so"
run mv -f "$SO.new" "$SO"   # a rename, never an overwrite: the running Hyprland has the old one mapped
# After a system update the plugin may no longer fit the new Hyprland: at every
# Hyprland start heal-glass.sh checks, and rebuilds it from this folder if needed
if ((!DRY)); then
  echo "$FINGERPRINT" > "$HOME/.local/lib/nothing-liquid/hyprglass.built-for"
  echo "$ROOT" > "$HOME/.local/lib/nothing-liquid/source"
  cp "$ROOT/heal-glass.sh" "$HOME/.local/lib/nothing-liquid/heal-glass.sh.new"
  mv -f "$HOME/.local/lib/nothing-liquid/heal-glass.sh.new" "$HOME/.local/lib/nothing-liquid/heal-glass.sh"
fi

# ── 1b. Quickshell ───────────────────────────────────────────────────────────
# The shell is made for the Quickshell build the dots pin (end-4's package
# recipe). Another build usually still runs it, but:
#   - builds from before 2026-03-25 take seconds longer to start, a black screen
#     after every login: their scan of the shell's files slows down with each
#     file (some 600 of them)
#   - a build made for an older Qt than the system's now can crash
# --quickshell builds the pinned one with makepkg, in ~/.cache, and installs it
# (pacman asks for your password). Without it this only says so.
QS_PKG=sdata/dist-arch/illogical-impulse-quickshell-git
qs_want="$(git -C "$DOTS" show "$REF:$QS_PKG/PKGBUILD" 2>/dev/null | sed -n "s/^_commit='\([0-9a-f]*\)'.*/\1/p" | head -1)"
qs_have="$(qs --version 2>/dev/null | sed -n 's/.*revision \([0-9a-f]*\).*/\1/p' | head -1)"
qs_why=""
# Quickshell's own Qt warning is in the running shell's log: only worth reading
# when that shell runs the installed Quickshell, not one replaced since it started
# (the restart below brings the new one)
qs_log_current() {
  local bin pid
  bin="$(readlink -f "$(command -v quickshell 2>/dev/null || command -v qs)" 2>/dev/null)"
  pid="$(pgrep -u "$USER" -fo -- '-c ii' 2>/dev/null)"
  [[ -n "$bin" && -n "$pid" ]] || return 0
  (( $(stat -c %Z "$bin") < $(date +%s) - $(ps -o etimes= -p "$pid") ))   # %Z: when it was installed (%Y is when it was built)
}
if [[ -n "$qs_want" && -n "$qs_have" && "$qs_want" != "$qs_have"* && "$qs_have" != "$qs_want"* ]]; then
  qs_why="your Quickshell (${qs_have:0:8}) is not the build this shell is made for (${qs_want:0:8}); older ones start seconds slower"
elif qs_log_current && qs log -c ii 2>/dev/null | head -5 | grep -q 'was built against Qt'; then
  qs_why="your Quickshell was built for an older Qt than the system has now, which can crash it"
fi
if [[ -n "$qs_why" ]] && ((QSBUILD)); then
  command -v makepkg >/dev/null || { warn "$qs_why"; warn "no makepkg here: update Quickshell with your distribution's own tools"; exit 1; }
  say "building Quickshell ${qs_want:0:8} (a few minutes); pacman then asks for your password to install it"
  if ! ((DRY)); then
    qs_build="${XDG_CACHE_HOME:-$HOME/.cache}/nothing-liquid/quickshell-build"
    rm -rf "$qs_build"; mkdir -p "$qs_build"
    git -C "$DOTS" archive "$REF" "$QS_PKG" | tar -x -C "$qs_build" --strip-components=3
    # The build tools it needs that aren't here yet: installed by makepkg -s, and
    # removed again below, together with installing the result (one password
    # prompt at the end, not one that times out during the build)
    qs_tools="$(cd "$qs_build" && makepkg --printsrcinfo | sed -n 's/^\tmakedepends = //p' | while read -r t; do pacman -Qq "$t" >/dev/null 2>&1 || echo "$t"; done)"
    ( cd "$qs_build" && BUILDDIR="$qs_build/build" PKGDEST="$qs_build" SRCDEST="$qs_build/src" makepkg -s )
    qs_pkg="$(ls "$qs_build"/illogical-impulse-quickshell-git-[0-9]*.pkg.tar.* | head -1)"
    # The build took minutes: whoever started it may have walked away. Call them
    # back, and if the password prompt runs out anyway, keep the package and say
    # how to finish rather than stopping without a word
    say "installing Quickshell: pacman asks for your password"
    printf '\a'
    notify-send -a "Nothing Liquid" -u critical "Quickshell is built" \
      "Enter your password in the terminal to install it." >/dev/null 2>&1 || true
    if ! sudo pacman -U --noconfirm "$qs_pkg"; then
      warn "Quickshell is built but not installed (the password prompt timed out or was refused). To finish:"
      warn "  sudo pacman -U $(printf '%q' "$qs_pkg")"
      # shellcheck disable=SC2086
      [[ -z "$qs_tools" ]] || warn "  sudo pacman -Rns $(echo $qs_tools)   # the build tools it added"
      warn "  ./install.sh                     # restarts the shell on it"
      exit 1
    fi
    # shellcheck disable=SC2086
    [[ -z "$qs_tools" ]] || sudo pacman -Rns --noconfirm $qs_tools || true
    rm -rf "$qs_build"
  fi
elif [[ -n "$qs_why" ]]; then
  warn "$qs_why"
  warn "to build and install the right one: ./install.sh --quickshell"
elif ((QSBUILD)); then
  say "Quickshell is already the build this shell is made for"
fi

# ── 2. dotfiles ──────────────────────────────────────────────────────────────
# The first install (before original/ existed) kept the originals in its backup.
ORIG_SEEN="$ORIG"   # where originals are looked up (a dry run has not copied them yet)
if [[ ! -d "$ORIG" && -f "$STATE/last-backup" && -d "$(cat "$STATE/last-backup")" ]]; then
  say "keeping the first install's backup as the originals"
  run cp -a "$(cat "$STATE/last-backup")" "$ORIG"
  ((DRY)) && ORIG_SEEN="$(cat "$STATE/last-backup")"
fi

# A live file is ours to replace if it is the fork point's version (untouched
# since you forked) or any version this fork ever shipped (an earlier install).
# Shipped includes where the branch pointed before a rebase (its reflog): a
# personal branch rebased onto new fork commits rewrites its own commits.
known_version() {
  local f="$1" live="$2" c
  git -C "$DOTS" show "$BASE_COMMIT:$f" 2>/dev/null | cmp -s - "$live" && return 0
  for c in $(git -C "$DOTS" rev-list "$BASE_COMMIT..$REF" -- "$f") $(git -C "$DOTS" reflog --format=%H "$REF" -- 2>/dev/null | sort -u); do
    git -C "$DOTS" show "$c:$f" 2>/dev/null | cmp -s - "$live" && return 0
  done
  return 1
}

mapfile -t files < <(git -C "$DOTS" diff --name-only --diff-filter=d "$BASE_COMMIT".."$REF" -- dots/)
# and the files the fork removes (end-4 has them, the fork doesn't): gone from ~/.config too
mapfile -t gone < <(git -C "$DOTS" diff --name-only --diff-filter=D "$BASE_COMMIT".."$REF" -- dots/)
# A change the fork made and later undid leaves the file as end-4 has it, so the
# diff above misses it, but an earlier install may have put the changed version
# in ~/.config: back to end-4's then, or away if the fork added it and dropped it
while IFS= read -r f; do
  if git -C "$DOTS" cat-file -e "$REF:$f" 2>/dev/null; then files+=("$f")
  elif ! git -C "$DOTS" cat-file -e "$BASE_COMMIT:$f" 2>/dev/null; then gone+=("$f"); fi
done < <(comm -23 <(git -C "$DOTS" log --format= --name-only --no-merges "$BASE_COMMIT".."$REF" -- dots/ | sort -u) \
                  <(git -C "$DOTS" diff --name-only "$BASE_COMMIT".."$REF" -- dots/ | sort -u))
blocked=0
for f in "${files[@]}" "${gone[@]}"; do
  rel="${f#dots/}"; live="$HOME/$rel"
  if [[ -e "$live" ]] && ! known_version "$f" "$live"; then
    warn "you have edited ~/$rel yourself"
    blocked=1
  fi
done
if ((blocked && !FORCE)); then
  warn "refusing to overwrite edited files; merge them by hand or rerun with --force (they still get backed up)"
  exit 1
fi

for f in "${files[@]}"; do
  rel="${f#dots/}"; live="$HOME/$rel"
  git -C "$DOTS" show "$REF:$f" | cmp -s - "$live" 2>/dev/null && continue   # already up to date
  if [[ -e "$live" ]]; then
    run mkdir -p "$(dirname "$BACKUP/$rel")"
    run cp -a "$live" "$BACKUP/$rel"
  fi
  # the first time we replace (or add) a file, remember what was there before
  if [[ ! -e "$ORIG_SEEN/$rel" && ! -e "$ORIG_SEEN/.new/$rel" ]]; then
    if [[ -e "$live" ]]; then
      run mkdir -p "$(dirname "$ORIG/$rel")"; run cp -a "$live" "$ORIG/$rel"
    else
      run mkdir -p "$(dirname "$ORIG/.new/$rel")"; run touch "$ORIG/.new/$rel"
    fi
  fi
  run mkdir -p "$(dirname "$live")"
  if ((DRY)); then echo "  would: write $REF:$f to $live"; else git -C "$DOTS" show "$REF:$f" > "$live"; fi
  say "updated ~/$rel"
done

for f in "${gone[@]}"; do
  rel="${f#dots/}"; live="$HOME/$rel"
  [[ -e "$live" ]] || continue
  run mkdir -p "$(dirname "$BACKUP/$rel")"
  run cp -a "$live" "$BACKUP/$rel"
  if [[ ! -e "$ORIG_SEEN/$rel" && ! -e "$ORIG_SEEN/.new/$rel" ]]; then
    run mkdir -p "$(dirname "$ORIG/$rel")"; run cp -a "$live" "$ORIG/$rel"
  fi
  run rm -f "$live"
  run rmdir --ignore-fail-on-non-empty "$(dirname "$live")"
  say "removed ~/$rel"
done

# ── 3. shell config ──────────────────────────────────────────────────────────
CFG="$HOME/.config/illogical-impulse/config.json"
CFG_REL=.config/illogical-impulse/config.json
if [[ -f "$CFG" ]]; then
  run mkdir -p "$BACKUP/.config/illogical-impulse"
  run cp -a "$CFG" "$BACKUP/$CFG_REL"
  if [[ ! -e "$ORIG_SEEN/$CFG_REL" && ! -e "$ORIG_SEEN/.new/$CFG_REL" ]]; then
    run mkdir -p "$ORIG/.config/illogical-impulse"; run cp -a "$CFG" "$ORIG/$CFG_REL"
  fi
elif [[ ! -e "$ORIG_SEEN/$CFG_REL" && ! -e "$ORIG_SEEN/.new/$CFG_REL" ]]; then
  # A fresh setup: the shell writes its config on its first run. Start one with
  # the glass on (the shell fills in the rest); undo removes it again
  run mkdir -p "$ORIG/.new/.config/illogical-impulse"; run touch "$ORIG/.new/$CFG_REL"
fi
if ((DRY)); then
  echo "  would: set appearance.liquidGlass.enable = true in $CFG"
else
  mkdir -p "$(dirname "$CFG")"
  python3 - "$CFG" <<'EOF'
import json, os, sys
path = sys.argv[1]
cfg = json.load(open(path)) if os.path.exists(path) else {}
glass = cfg.setdefault("appearance", {}).setdefault("liquidGlass", {})
glass.setdefault("tint", 0.10)
glass.setdefault("contentTransparency", 0.78)
glass.setdefault("accentColor", "#D71921")
glass["enable"] = True
json.dump(cfg, open(path, "w"), indent=2)
EOF
  say "enabled appearance.liquidGlass"
fi

((DRY)) && { say "dry run: nothing changed"; exit 0; }
[[ -d "$BACKUP" ]] && echo "$BACKUP" > "$STATE/last-backup"

# ── 4. apply ─────────────────────────────────────────────────────────────────
# Only inside Hyprland: from another desktop (the GUI installer, run from GNOME
# or KDE) this would start the shell over that desktop
if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
  say "reloading Hyprland and the glass plugin, restarting the shell"
  if hyprctl plugin list 2>/dev/null | grep -q '^Plugin hyprglass'; then
    # already running an older build: swap it (a config reload alone keeps the old one)
    hyprctl plugin unload "$SO" >/dev/null 2>&1 || true
    hyprctl plugin load "$SO" >/dev/null 2>&1 || true
  fi
  hyprctl reload >/dev/null || true
  # A reload doesn't always load it (after logging in with a build for an older
  # Hyprland, whose load failed): then load it directly
  loaded() { hyprctl plugin list 2>/dev/null | grep -q '^Plugin hyprglass'; }
  for _ in 1 2 3 4 5; do loaded && break; sleep 0.4; done
  loaded || hyprctl plugin load "$SO" >/dev/null 2>&1 || true
  qs -c ii kill >/dev/null 2>&1 || true
  # A shell started by another Quickshell version doesn't hear that (after
  # --quickshell, or a package update): stop this session's by process, or the
  # new one starts beside it and there are two bars
  for pid in $(pgrep -u "$USER" -x qs; pgrep -u "$USER" -x quickshell); do
    { tr '\0' '\n' < "/proc/$pid/environ"; } 2>/dev/null | grep -qx "HYPRLAND_INSTANCE_SIGNATURE=$HYPRLAND_INSTANCE_SIGNATURE" || continue
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q -- '-c ii ' && kill "$pid" 2>/dev/null || true
  done
  for _ in 1 2 3 4 5 6 7 8 9 10; do qs -c ii ipc call TEST_ALIVE >/dev/null 2>&1 || break; sleep 0.2; done
  setsid -f qs -c ii >/dev/null 2>&1 || true
  pkill -USR1 -x kitty 2>/dev/null || true   # open kitty windows re-read kitty.conf (see-through background)
  say "done. Windows are glass where apps draw see-through: kitty and foot now, Dolphin and other Qt apps once reopened."
  say "SUPER+H minimizes into the dock, SUPER+SHIFT+H brings it back. Click glass to light it."
else
  say "done. Log in to Hyprland to see it (pick Hyprland on the login screen)."
fi
say "originals: $ORIG   (undo: ./uninstall.sh)"

# ── 5. does light/dark reach the apps? ──────────────────────────────────────
# The shell's switch sets GNOME's colour scheme. Firefox, Electron and GTK4 apps
# read it through the GTK portal; a session-wide GTK_THEME pins GTK apps to one
# theme (and to Adwaita's light one when that theme isn't installed).
if [[ "$(systemctl --user is-enabled xdg-desktop-portal-gtk.service 2>/dev/null)" == masked ]]; then
  warn "xdg-desktop-portal-gtk is masked, so apps never hear light/dark. Fix: systemctl --user unmask xdg-desktop-portal-gtk.service"
fi
if [[ -n "${GTK_THEME:-}" ]]; then
  warn "GTK_THEME=$GTK_THEME is set for the whole session (look in /etc/environment), so GTK apps ignore light/dark. Remove it and log in again"
fi
