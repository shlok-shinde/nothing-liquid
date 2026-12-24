#!/usr/bin/env bash
# Keeps the Bluetooth radio awake, for a steady connection:
#
#   bluetooth/install.sh              set it up (asks for sudo)
#   bluetooth/install.sh --uninstall  let the radio nap again
#   bluetooth/install.sh --status     what each radio is doing now
#
# The kernel lets a USB Bluetooth radio (btusb: nearly every laptop's, the ones on
# a Wi-Fi + Bluetooth card too) sleep 2 seconds after it last had something to
# send. Many wake from that slowly, Realtek's combo cards (RTL8852BE, RTL8822CE,
# RTL8852CE ...) most of all: earbuds stutter or cut out for a moment, mice and
# keyboards lag, and a device sometimes fails to reconnect. This turns that nap
# off (btusb enable_autosuspend=n, in /etc/modprobe.d) and wakes the radios now,
# so no restart is needed. It costs a few milliwatts while Bluetooth is on;
# switched off, the radio is off either way.
set -euo pipefail

CONF=/etc/modprobe.d/nothing-liquid-bluetooth.conf
PARAM=/sys/module/btusb/parameters/enable_autosuspend

say() { printf '\033[1m·\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m!\033[0m %s\n' "$*" >&2; exit 1; }

# The USB devices btusb drives (its interfaces are <device>:<config>.<n>)
radios() {
  local i
  for i in /sys/bus/usb/drivers/btusb/*:*; do
    [[ -e "$i" ]] && dirname "$(readlink -f "$i")"
  done | sort -u
}
name() { cat "$1/product" 2>/dev/null || basename "$1"; }

case "${1:-}" in
  --status)
    [[ -f "$CONF" ]] && say "set up ($CONF)" || say "not set up"
    found=0
    while read -r d; do
      found=1
      say "$(name "$d"): $(<"$d/power/runtime_status"), power/control=$(<"$d/power/control")"
    done < <(radios)
    ((found)) || say "no USB Bluetooth radio here"
    exit 0 ;;
  --uninstall)
    sudo rm -f "$CONF"
    [[ -e "$PARAM" ]] && { echo Y | sudo tee "$PARAM" >/dev/null || true; }
    while read -r d; do
      echo auto | sudo tee "$d/power/control" >/dev/null && say "$(name "$d") may nap again"
    done < <(radios)
    say "done"
    exit 0 ;;
  "") ;;
  *) die "unknown option $1" ;;
esac

[[ -n "$(radios)" ]] || { say "no USB Bluetooth radio here: nothing to do"; exit 0; }

say "keeping the Bluetooth radio awake ($CONF)"
sudo install -D -m 644 /dev/stdin "$CONF" <<'EOF'
# Nothing Liquid (bluetooth/install.sh): the Bluetooth radio stays awake while
# it's on. Its USB autosuspend makes many radios (Realtek's Wi-Fi + Bluetooth
# cards most of all) stutter, lag and drop connections.
options btusb enable_autosuspend=n
EOF
# For radios that come back later (after sleep, or switched off and on) ...
[[ -e "$PARAM" ]] && { echo N | sudo tee "$PARAM" >/dev/null || true; }
# ... and the ones here now
while read -r d; do
  echo on | sudo tee "$d/power/control" >/dev/null && say "$(name "$d"): awake"
done < <(radios)
say "done"
