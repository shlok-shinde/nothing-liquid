#!/usr/bin/env bash
# Is every file of this repository and its submodules (dots, hyprglass) whole?
#   - no merge conflict markers left in a text file
#   - every shell script, Python file, Lua config and JSON file parses
#   - the repository's own shell scripts have no errors ShellCheck finds
#   - its own code does nothing plainly unsafe (unchecked downloads, open permissions)
# .github/workflows/checks.yml runs it on every push; it runs locally too:
#   .github/scripts/check-files.sh
# Needs: git, bash, python3, luac (Lua 5.5, as Hyprland), shellcheck (optional).
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"

failed=0
fail() { # file, message (as a GitHub annotation in CI)
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::error file=$1::$2"; else echo "FAIL $1: $2"; fi
  failed=1
}

shell=() python=() lua=() json=() text=()
while IFS= read -r f; do
  [[ -f "$f" && ! -L "$f" ]] || continue
  grep -Iq . "$f" 2>/dev/null || continue # binary (or empty)
  text+=("$f")
  first="$(head -n1 "$f")"
  case "$f" in
    *.sh | *.bash) shell+=("$f") ;;
    *.py) python+=("$f") ;; # (some start with a sh line that starts python)
    *.lua) lua+=("$f") ;;
    *.json) json+=("$f") ;;
    *.*) ;;
    *)
      if [[ "$first" == '#!'*python* ]]; then python+=("$f")
      elif [[ "$first" =~ ^#!.*[/\ ](ba)?sh([[:space:]]|$) ]]; then shell+=("$f")
      fi ;;
  esac
done < <(git ls-files --recurse-submodules)

# Conflict markers: a merge left half-done
for f in "${text[@]}"; do
  if line="$(grep -nE '^(<{7}|>{7}) ' "$f" | head -n1)" && [[ -n "$line" ]]; then
    fail "$f" "merge conflict marker at line ${line%%:*}"
  fi
done

# Shell: bash -n. A script can keep data after a top-level `exit` (an emoji list):
# only what comes before it is code
for f in "${shell[@]}"; do
  if ! out="$(awk '{ print } /^exit( [0-9]+)?$/ { exit }' "$f" | bash -n 2>&1)"; then
    fail "$f" "shell syntax: ${out//$'\n'/ }"
  fi
done

# Python: parses (no imports run)
if ((${#python[@]})); then
  while IFS=$'\t' read -r f msg; do
    fail "$f" "python syntax: $msg"
  done < <(python3 - "${python[@]}" <<'EOF'
import ast, sys, warnings
warnings.simplefilter("ignore") # (style warnings: not this check's business)
for path in sys.argv[1:]:
    try:
        ast.parse(open(path, "rb").read(), path)
    except SyntaxError as e:
        print(f"{path}\tline {e.lineno}: {e.msg}")
EOF
)
fi

# Lua (Hyprland's config): luac -p
for f in "${lua[@]}"; do
  if ! out="$(luac -p "$f" 2>&1)"; then
    fail "$f" "lua syntax: ${out//$'\n'/ }"
  fi
done

# JSON
if ((${#json[@]})); then
  while IFS=$'\t' read -r f msg; do
    fail "$f" "json: $msg"
  done < <(python3 - "${json[@]}" <<'EOF'
import json, sys
for path in sys.argv[1:]:
    try:
        json.load(open(path, encoding="utf-8"))
    except Exception as e:
        print(f"{path}\t{e}")
EOF
)
fi

# ShellCheck, errors only, on this repository's own scripts (not the submodules':
# end-4's and hyprnux's have their own style)
own=()
for f in "${shell[@]}"; do
  [[ "$f" == dots/* || "$f" == hyprglass/* ]] || own+=("$f")
done
if command -v shellcheck >/dev/null; then
  if ((${#own[@]})) && ! shellcheck -S error -f gcc "${own[@]}" >/tmp/shellcheck.out 2>&1; then
    while IFS= read -r line; do
      fail "${line%%:*}" "shellcheck: ${line#*: }"
    done </tmp/shellcheck.out
  fi
else
  echo "(shellcheck not installed: skipped)"
fi

# Plainly unsafe: a download nobody can vouch for, a file anybody can change, a
# package without its signature, root without a password
unsafe='(curl|wget) .*(--insecure|--no-check-certificate)|curl (.* )?-[a-zA-Z]*k( |$)|(curl|wget) [^#]*http://|(curl|wget) [^|#]*\| *(sudo )?(ba|z)?sh( |$)'
unsafe+='|sslVerify[ =]+false|SigLevel *= *(Never|.*TrustAll)|chmod (-R )?(0?777|666|[ao]*[ao]\+[rx]*w)|NOPASSWD|PermitEmptyPasswords +yes'
for f in "${text[@]}"; do
  case "$f" in dots/* | hyprglass/* | .github/* | *.md) continue ;; esac
  while IFS= read -r line; do
    fail "$f" "unsafe, line ${line%%:*}: ${line#*:}"
  done < <(grep -nE "$unsafe" "$f")
done

echo "checked ${#text[@]} text files: ${#shell[@]} shell, ${#python[@]} python, ${#lua[@]} lua, ${#json[@]} json (${#own[@]} scripts of our own through shellcheck)"
exit "$failed"
