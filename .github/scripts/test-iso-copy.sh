#!/usr/bin/env bash
# Does the USB image's copy of Nothing Liquid hold only what is released, and can a
# system installed from it update? This runs the copy steps of iso/build.sh and
# installer/live/install-system.sh, and the update steps of installer/get.sh and the
# installer window, as they are written there. The build folder is a throwaway one with
# private branches and a stash planted in it, and GitHub is a stand-in on this computer.
# Then the same for systems installed from every image released so far: they have to
# get to this version without a new image.
#   .github/scripts/test-iso-copy.sh
# Needs git, python3 and the submodules checked out (one fetch of end-4's from GitHub).
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T="$(mktemp -d)"
server=
trap '[[ -z "$server" ]] || kill "$server" 2>/dev/null; rm -rf "$T"' EXIT
CANARY="planted-private-$RANDOM$RANDOM"
SUBS=(dots hyprglass)
declare -A GH=([dots]=dots-hyprland [hyprglass]=hyprglass)
failed=0
ok()   { echo "ok    $*"; }
bad()  { if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::error title=USB image::$*"; else echo "FAIL  $*"; fi; failed=1; }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }
lines() { # file, awk start, awk end: that part of a script, which has to be there
  local out; out="$(awk "$2{p=1} p&&$3{exit} p" "$1")"
  [[ -n "$out" ]] || { echo "::error::$1 changed: test-iso-copy.sh no longer finds its steps" >&2; exit 1; }
  printf '%s\n' "$out"
}

port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
export HOME="$T/home" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_TERMINAL_PROMPT=0
mkdir -p "$HOME" "$T/hub"
git config --global user.name tester
git config --global user.email tester@example.invalid
git config --global init.defaultBranch work
git config --global advice.detachedHead false
git config --global --add safe.directory '*'
git config --global "url.git://127.0.0.1:$port/.insteadOf" https://github.com/shlok-shinde/

# ── the stand-in GitHub, and a build folder with private things in it ────────
stand_in() { # source, name, commit, branch
  git init -q --bare "$T/hub/$2.git"
  git -C "$T/hub/$2.git" fetch -q --no-tags --update-shallow "file://$1" "$3:refs/heads/$4"
  git -C "$T/hub/$2.git" symbolic-ref HEAD "refs/heads/$4"
}
plant() { # a repository: a private branch, a stash, and a commit nobody refers to
  local at; at="$(git -C "$1" rev-parse HEAD)"
  git -C "$1" checkout -q -b mine-local
  echo "$CANARY" > "$1/$CANARY"; git -C "$1" add "$CANARY"; git -C "$1" commit -q -m "$CANARY branch"
  echo "$CANARY 2" > "$1/$CANARY"; git -C "$1" commit -q -a -m "$CANARY dropped"; git -C "$1" reset -q --hard HEAD~1
  echo "$CANARY 3" > "$1/$CANARY"; git -C "$1" stash push -q -m "$CANARY stash"
  git -C "$1" checkout -q "${2:-$at}"
}
root="$T/build folder"   # (spaces, as a drive's name has)
stand_in "$SRC" nothing-liquid HEAD work
git clone -q "file://$T/hub/nothing-liquid.git" "$root"
for s in "${SUBS[@]}"; do
  pin="$(git -C "$root" rev-parse "HEAD:$s")"
  stand_in "$SRC/$s" "${GH[$s]}" "$pin" nothing-liquid
  depth=(); [[ $s == hyprglass ]] && depth=(--depth 3)   # a shallow one has to work too
  git clone -q "${depth[@]}" "file://$T/hub/${GH[$s]}.git" "$root/$s"
  git -C "$root/$s" checkout -q "$pin"
  plant "$root/$s"
done
plant "$root" work
git daemon --reuseaddr --listen=127.0.0.1 --port="$port" --export-all --base-path="$T/hub" "$T/hub" 2>/dev/null &
server=$!
for _ in $(seq 50); do git ls-remote -q https://github.com/shlok-shinde/hyprglass.git >/dev/null 2>&1 && break; sleep 0.1; done

# ── iso/build.sh's copy, then the disk installer's ───────────────────────────
usb="$T/usb/airootfs/usr/share/nothing-liquid/repo"
( say() { :; }; ROOT="$root"; PROFILE="$T/usb"; REPO_URL=https://github.com/shlok-shinde/nothing-liquid.git
  steps="$(lines "$SRC/iso/build.sh" '/^repo="\$PROFILE/' '/^say "the Doto/')"; eval "$steps" ) 2>"$T/log" || { cat "$T/log"; bad "iso/build.sh's copy step fails"; exit 1; }
( say() { :; }; in_target() { :; }; T="$T/disk"; NL_USER=u; NL_REPO="$usb"; NL_REPO_URL=https://github.com/shlok-shinde/nothing-liquid.git
  steps="$(lines "$SRC/installer/live/install-system.sh" '/^home="\$T\/home/' '/^in_target chown/')"; eval "$steps" ) 2>"$T/log" || { cat "$T/log"; bad "the disk installer's copy step fails"; exit 1; }
disk="$T/disk/home/u/.local/share/nothing-liquid/repo"

no_canary() {
  local n; n="$(git -C "$1" cat-file --batch-all-objects --batch | grep -ac "$CANARY" || true)"
  [[ "$n" == 0 ]]
}
from_github() { [[ "$(git -C "$1" config --local remote.origin.url)" == "https://github.com/shlok-shinde/$2.git" ]]; }
names_no_folder() { ! grep -rqaF --exclude-dir=objects "$root" "$1/.git"; }
at() { [[ "$(git -C "$1" rev-parse HEAD)" == "$2" && -z "$(git -C "$1" status --porcelain)" ]]; }
check "(the planted commits are there to be found)" eval '! no_canary "$root" && ! no_canary "$root/dots" && ! no_canary "$root/hyprglass"'
for c in usb disk; do
  d="${!c}"
  check "$c: the released commit, complete" at "$d" "$(git -C "$root" rev-parse work)"
  check "$c: nothing private in nothing-liquid" no_canary "$d"
  check "$c: nothing-liquid updates from GitHub" from_github "$d" nothing-liquid
  check "$c: the build folder isn't named" names_no_folder "$d"
  for s in "${SUBS[@]}"; do
    check "$c: $s at the pinned commit" at "$d/$s" "$(git -C "$root" rev-parse "work:$s")"
    check "$c: nothing private in $s" no_canary "$d/$s"
    check "$c: $s updates from GitHub" from_github "$d/$s" "${GH[$s]}"
  done
done
rm -rf "$T/usb"   # the stick is out

# ── a new version comes out ──────────────────────────────────────────────────
declare -A NEW
for s in "${SUBS[@]}"; do
  h="$T/hub/${GH[$s]}.git"
  NEW[$s]="$(git -C "$h" commit-tree "nothing-liquid^{tree}" -p nothing-liquid -m new)"
  git -C "$h" update-ref refs/heads/nothing-liquid "${NEW[$s]}"
done
h="$T/hub/nothing-liquid.git"
export GIT_INDEX_FILE="$T/index"
git -C "$h" read-tree work
for s in "${SUBS[@]}"; do git -C "$h" update-index --cacheinfo "160000,${NEW[$s]},$s"; done
NEW[main]="$(git -C "$h" commit-tree "$(git -C "$h" write-tree)" -p work -m new)"
unset GIT_INDEX_FILE
git -C "$h" update-ref refs/heads/work "${NEW[main]}"

get="$(lines "$SRC/installer/get.sh" '/^if \[\[ -d "\$DEST\/.git"/' '/^else/')
fi"
app() { # the update command of an installer window, for a folder
  python3 - "$1" "$2" <<'PY'
import ast, shlex, sys
for n in ast.walk(ast.parse(open(sys.argv[1]).read())):
    if isinstance(n, ast.Call) and getattr(n.func, "id", "") == "Step" and getattr(n.args[0], "value", "") == "pull":
        print(eval(compile(ast.Expression(n.args[3]), "step", "eval"), {"R": shlex.quote(sys.argv[2])}))
PY
}
arrived() { at "$1" "${NEW[main]}" && at "$1/dots" "${NEW[dots]}" && at "$1/hyprglass" "${NEW[hyprglass]}"; }
update() { # get|app, folder
  if [[ $1 == get ]]; then ( say() { echo "$*"; }; DEST="$2"; eval "$get" ) >"$T/log" 2>&1
  else local cmd; cmd="$(app "$SRC/installer/nothing-liquid-installer" "$2")"; [[ -n "$cmd" ]] && bash -c "$cmd" >"$T/log" 2>&1; fi || { cat "$T/log"; return 1; }
  arrived "$2" || { cat "$T/log"; return 1; }
}
window() { # folder: its own installer's Update and Try again, then closed, opened and again
  local cmd
  : >"$T/log"
  for _ in opened reopened; do
    cmd="$(app "$1/installer/nothing-liquid-installer" "$1")"
    [[ -n "$cmd" ]] || return 1
    for _ in update try-again; do bash -c "$cmd" >>"$T/log" 2>&1 && arrived "$1" && return; done
  done
  cat "$T/log"; return 1
}
for how in get app; do
  cp -a "$disk" "$T/$how"
  check "$how: updates a new install" update "$how" "$T/$how"
  # as the images up to 2026.12.24 left it
  cp -a "$disk" "$T/$how-old"
  for s in "${SUBS[@]}"; do
    git -C "$T/$how-old" config --remove-section "submodule.$s"
    git -C "$T/$how-old/$s" remote set-url origin "/usr/share/nothing-liquid/repo/$s"
  done
  check "$how: repairs and updates an install from an older USB" update "$how" "$T/$how-old"
done

# ── every image released so far ──────────────────────────────────────────────
# (up to 2026.12.24 the window's own update fails twice, and brings its repair with
# the second try)
git -C "$h" fetch -q --no-tags "file://$SRC" "+refs/tags/v*:refs/tags/v*"
images=0
for v in $(git -C "$h" tag -l 'v*'); do
  if ! git -C "$h" merge-base --is-ancestor "$v" work; then
    # The images are made from the nvidia branch
    ! grep -q 'NL_BRANCH:-nvidia' "$SRC/installer/get.sh" || bad "$v isn't in this branch's history: installs from it can't update to it"
    continue
  fi
  images=$((images + 1))
  stick="$T/stick/$v"
  git clone -q "file://$h" "$stick"
  git -C "$stick" reset -q --hard "$v"
  for s in "${SUBS[@]}"; do
    git clone -q "file://$T/hub/${GH[$s]}.git" "$stick/$s"
    git -C "$stick/$s" checkout -q "$(git -C "$stick" rev-parse "HEAD:$s")" || { bad "$v: its $s isn't in the history of today's"; continue 2; }
  done
  git -C "$h" show "$v:installer/live/install-system.sh" >"$T/install-system.sh"
  ( say() { :; }; in_target() { :; }; T="$T/disk-$v"; NL_USER=u; NL_REPO="$stick"; NL_REPO_URL=https://github.com/shlok-shinde/nothing-liquid.git
    steps="$(lines "${T%/*}/install-system.sh" '/^home="\$T\/home/' '/^in_target chown/')"; eval "$steps" )
  rm -rf "$T/stick"
  old="$T/disk-$v/home/u/.local/share/nothing-liquid/repo"
  cp -a "$old" "$T/get-$v"
  check "installed from $v: updates by get.sh" update get "$T/get-$v"
  check "installed from $v: updates by its window" window "$old"
  rm -rf "$T/get-$v" "$T/disk-$v"
done
if grep -q 'NL_BRANCH:-nvidia' "$SRC/installer/get.sh"; then
  check "found the released images ($images)" test "$images" -gt 0
else
  echo "($images released images are in this branch's history: they follow nvidia)"
fi
exit "$failed"
