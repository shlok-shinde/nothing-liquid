#!/usr/bin/env bash
# Nothing Liquid for NVIDIA RTX laptops (an Intel or AMD GPU for the screen, and an
# NVIDIA RTX / GTX 16 next to it):
#
#   nvidia/install.sh              install (asks for sudo)
#   nvidia/install.sh --uninstall  take the power setup out again (the driver stays)
#   nvidia/install.sh --status     what the GPU is doing now
#
# What it sets up:
#   - NVIDIA's driver, if there's none yet: the open kernel modules (what NVIDIA
#     recommends from Turing on; built for each of your kernels, with DKMS),
#     nvidia-utils, and nvidia-prime for prime-run <app>
#   - runtime power management (NVreg_DynamicPowerManagement=0x02): the GPU powers
#     off whenever nothing uses it, and on again when an app does
#   - SDDM's login screen on the integrated GPU (greeter-xorg.conf): its X server
#     otherwise takes the NVIDIA GPU too and keeps it through your whole session
#   - /dev/dri/nl-igpu and nl-dgpu (61-nothing-liquid-gpu.rules), so Hyprland can be
#     told to run on the integrated GPU: a Hyprland holding the NVIDIA GPU open keeps
#     it awake all the time (the dots' hyprland/gpu.lua does that at login)
#   - nothing-liquid-gpu-power.service (gpu-power): NVIDIA's Dynamic Boost in the
#     performance profile, off in the others. power-profiles-daemon is installed if
#     no profile daemon is there
#   - Firefox without NVIDIA's EGL driver (its launcher entry, and a firefox command
#     in ~/.local/bin for SUPER+W and terminals), so its video decoder doesn't keep
#     the NVIDIA GPU awake
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB=/usr/local/lib/nothing-liquid
UNIT=/etc/systemd/system/nothing-liquid-gpu-power.service
RULES=/etc/udev/rules.d/61-nothing-liquid-gpu.rules
MODPROBE=/etc/modprobe.d/nothing-liquid-nvidia.conf
GREETER_XORG=/etc/nothing-liquid/greeter-xorg.conf
SDDM_DROPIN=/etc/sddm.conf.d/30-nothing-liquid-gpu.conf
GREETER_X=/usr/local/lib/nothing-liquid/greeter-X
SDDM_CONF=/etc/sddm.conf
FIREFOX_DESKTOP=/usr/share/applications/firefox.desktop
FIREFOX_OVERRIDE="${XDG_DATA_HOME:-$HOME/.local/share}/applications/firefox.desktop"
FIREFOX_MARK="# Nothing Liquid (nvidia/install.sh): Firefox with Mesa's EGL only, so the NVIDIA GPU can sleep"
FIREFOX_BIN=/usr/bin/firefox
FIREFOX_WRAPPER="$HOME/.local/bin/firefox"
MESA_EGL=/usr/share/glvnd/egl_vendor.d/50_mesa.json

say()  { printf '\033[1m·\033[0m %s\n' "$*"; }
warn() { printf '\033[31m·\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m!\033[0m %s\n' "$*" >&2; exit 1; }

case "${1:-}" in
  --status)
    exec bash "$HERE/gpu-power" status ;;
  --uninstall)
    say "bringing the GPU back if an earlier version took it off the bus"
    [[ -x "$LIB/gpu-power" ]] && sudo "$LIB/gpu-power" on
    sudo systemctl disable --now nothing-liquid-gpu-power.service 2>/dev/null || true
    [[ -f "$SDDM_CONF" ]] && sudo sed -i -e "s| -config $GREETER_XORG||" -e "s|^ServerPath=$GREETER_X\$|ServerPath=/usr/bin/X|" "$SDDM_CONF"
    sudo rm -f "$UNIT" "$RULES" "$MODPROBE" "$LIB/gpu-power" "$GREETER_XORG" "$SDDM_DROPIN" "$GREETER_X"
    for f in "$FIREFOX_OVERRIDE" "$FIREFOX_WRAPPER"; do
      grep -qxF "$FIREFOX_MARK" "$f" 2>/dev/null && rm -f "$f"
    done
    sudo rmdir --ignore-fail-on-non-empty "$LIB" 2>/dev/null || true
    sudo systemctl daemon-reload
    sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=drm
    say "done. NVIDIA's driver stays; Hyprland goes back to using both GPUs at the next login"
    exit 0 ;;
  "") ;;
  *) die "unknown option $1" ;;
esac

# ── the GPU ──────────────────────────────────────────────────────────────────
# (from sysfs: lspci isn't on every fresh Arch)
gpu="" other=""
for d in /sys/bus/pci/devices/*; do
  [[ "$(<"$d/class")" == 0x03* ]] || continue
  if [[ "$(<"$d/vendor")" == 0x10de ]]; then gpu="${gpu:-$d}"; else other="$d"; fi
done
[[ -n "$gpu" ]] || die "no NVIDIA GPU here"
id="$(<"$gpu/device")"
# Turing (RTX 20, GTX 16) and newer start at 0x1e00; the open modules need them
(( id >= 0x1e00 )) || die "this NVIDIA GPU ($id) is older than an RTX 20 / GTX 16: NVIDIA's open driver doesn't support it"
[[ -n "$other" ]] || warn "no integrated GPU next to it (a desktop PC?): the driver goes in, but the GPU stays on all the time"

# Anything else switching the GPU on and off fights with this, and can leave it worse
# off: a GPU unbound from its driver can't power itself down at all. Known tools,
# then enabled local services whose scripts (and the scripts those call) unbind or
# remove it. Named, not touched.
conflicts=()
for s in supergfxd optimus-manager nvidia-persistenced; do
  systemctl is-enabled --quiet "$s.service" 2>/dev/null && conflicts+=("$s.service")
done
for u in /etc/systemd/system/*.service; do
  [[ "$u" == "$UNIT" ]] && continue
  systemctl is-enabled --quiet "${u##*/}" 2>/dev/null || continue
  mapfile -t files < <(sed -n 's/^ExecStart=[-@!+:]*//p' "$u" | grep -oE '/[A-Za-z0-9_./-]+')
  mapfile -t more < <(cat "${files[@]}" 2>/dev/null | grep -aoE '/(usr/local|etc|opt|home)/[A-Za-z0-9_./-]+' | sort -u)
  grep -qsaE 'drivers/nvidia/unbind|devices/[^ ]*/remove|bbswitch' "$u" "${files[@]}" "${more[@]}" \
    && conflicts+=("${u##*/}")
done
for s in "${conflicts[@]}"; do
  warn "$s also switches the NVIDIA GPU (or keeps it awake): turn it off, then restart:"
  warn "  sudo systemctl disable --now $s"
done

# ── the driver ───────────────────────────────────────────────────────────────
pkgs=()
if grep -qE '^nvidia(-[0-9]+xx)?-utils$' < <(pacman -Qq); then
  say "NVIDIA's driver is installed: keeping it"
else
  # One headers package per installed kernel, for DKMS to build the module against
  mapfile -t kernels < <(pacman -Qqo /usr/lib/modules/*/pkgbase 2>/dev/null | sort -u)
  ((${#kernels[@]})) || die "couldn't tell which kernels are installed"
  pkgs+=(nvidia-open-dkms nvidia-utils)
  for k in "${kernels[@]}"; do pkgs+=("$k-headers"); done
  say "NVIDIA's driver, for ${kernels[*]}"
fi
pacman -Qq nvidia-prime >/dev/null 2>&1 || pkgs+=(nvidia-prime)
if grep -qx multilib < <(pacman-conf --repo-list 2>/dev/null); then
  grep -qE '^lib32-nvidia(-[0-9]+xx)?-utils$' < <(pacman -Qq) || pkgs+=(lib32-nvidia-utils)  # (Steam and 32-bit games)
fi
# The power profiles: power-profiles-daemon, or tuned's stand-in for it; TLP and
# auto-cpufreq do the same job their own way and conflict with it
if ! pacman -Qq power-profiles-daemon >/dev/null 2>&1 && ! pacman -Qq tuned-ppd >/dev/null 2>&1; then
  if pacman -Qq tlp >/dev/null 2>&1 || pacman -Qq auto-cpufreq >/dev/null 2>&1; then
    warn "TLP or auto-cpufreq manages power here: the GPU stays on demand (no power profiles to follow)"
  else
    pkgs+=(power-profiles-daemon)
  fi
fi
if ((${#pkgs[@]})); then
  say "installing ${pkgs[*]}"
  sudo pacman -S --needed --noconfirm "${pkgs[@]}"
fi
if pacman -Qq power-profiles-daemon >/dev/null 2>&1; then
  sudo systemctl enable --now power-profiles-daemon.service >/dev/null 2>&1 || true
fi

# ── power ────────────────────────────────────────────────────────────────────
say "runtime power management: the GPU powers off when nothing uses it"
printf '%s\n' "# Nothing Liquid (nvidia/install.sh): the GPU powers off when idle (runtime D3)" \
  "options nvidia NVreg_DynamicPowerManagement=0x02" | sudo tee "$MODPROBE" >/dev/null
# (rebuilt only where the driver is part of the initramfs, as some setups have it)
if grep -qE '^MODULES=.*nvidia' /etc/mkinitcpio.conf /etc/mkinitcpio.conf.d/*.conf 2>/dev/null; then
  say "the driver starts early here: rebuilding the initramfs"
  sudo mkinitcpio -P
fi

say "names for the two GPUs: /dev/dri/nl-igpu and nl-dgpu"
sudo install -D -m 644 "$HERE/61-nothing-liquid-gpu.rules" "$RULES"
sudo udevadm control --reload
sudo udevadm trigger --subsystem-match=drm --action=change
sudo udevadm settle

# SDDM's X server: the integrated GPU alone. /etc/sddm.conf wins over the drop-ins,
# so a ServerArguments line there gets the option itself.
dm="$(basename "$(readlink -f /etc/systemd/system/display-manager.service)" .service)"
sddm_server="$(cat /usr/lib/sddm/sddm.conf.d/*.conf /etc/sddm.conf.d/*.conf "$SDDM_CONF" 2>/dev/null \
  | sed -n 's/^DisplayServer=//p' | tail -1)"
if [[ "$dm" == sddm && "${sddm_server:-x11}" == x11 ]]; then
  say "the login screen on the integrated GPU (from the next time it shows)"
  sudo install -D -m 644 "$HERE/greeter-xorg.conf" "$GREETER_XORG"
  # ...started through greeter-X, with Mesa's EGL alone: NVIDIA's wakes the GPU
  sudo install -D -m 755 "$HERE/greeter-X" "$GREETER_X"
  if grep -q '^ServerArguments=' "$SDDM_CONF" 2>/dev/null; then
    grep -q -- "-config $GREETER_XORG" "$SDDM_CONF" \
      || sudo sed -i "s|^ServerArguments=.*|& -config $GREETER_XORG|" "$SDDM_CONF"
    args_dropin=()
  else
    args_dropin=("ServerArguments=-nolisten tcp -config $GREETER_XORG")
  fi
  # A ServerPath in /etc/sddm.conf is replaced only when it is the stock one
  if grep -q '^ServerPath=' "$SDDM_CONF" 2>/dev/null; then
    sudo sed -i "s|^ServerPath=/usr/bin/X\$|ServerPath=$GREETER_X|" "$SDDM_CONF"
    path_dropin=()
  else
    path_dropin=("ServerPath=$GREETER_X")
  fi
  if (( ${#args_dropin[@]} + ${#path_dropin[@]} )); then
    printf '%s\n' "# Nothing Liquid (nvidia/install.sh): the login screen's X server on the integrated GPU" \
      "[X11]" "${args_dropin[@]}" "${path_dropin[@]}" | sudo tee "$SDDM_DROPIN" >/dev/null
  else
    sudo rm -f "$SDDM_DROPIN"
  fi
fi

say "Dynamic Boost in the performance profile (nothing-liquid-gpu-power.service)"
sudo install -D -m 755 "$HERE/gpu-power" "$LIB/gpu-power"
sudo install -D -m 644 "$HERE/nothing-liquid-gpu-power.service" "$UNIT"
# Dynamic Boost runs in the performance profile only: gpu-power starts and stops it
if systemctl cat nvidia-powerd.service >/dev/null 2>&1; then
  sudo systemctl disable nvidia-powerd.service >/dev/null 2>&1 || true
fi
sudo systemctl daemon-reload
sudo systemctl enable nothing-liquid-gpu-power.service >/dev/null
sudo systemctl restart nothing-liquid-gpu-power.service

# Firefox's video decoder loads every EGL vendor's driver, NVIDIA's first, and holds
# the NVIDIA GPU open (awake) for as long as it lives, though Firefox draws and decodes
# on the integrated GPU. Its launcher entry with Mesa's EGL alone: the same Firefox, the
# NVIDIA GPU asleep. Rewritten from Firefox's own entry each time this runs.
if [[ -n "$other" && -f "$FIREFOX_DESKTOP" && -f "$MESA_EGL" ]]; then
  if [[ -e "$FIREFOX_OVERRIDE" ]] && ! grep -qxF "$FIREFOX_MARK" "$FIREFOX_OVERRIDE"; then
    warn "$FIREFOX_OVERRIDE is your own: left alone (Firefox playing video may keep the NVIDIA GPU awake)"
  else
    say "Firefox: video on the integrated GPU only, so the NVIDIA one can sleep meanwhile"
    mkdir -p "$(dirname "$FIREFOX_OVERRIDE")"
    { printf '%s\n' "$FIREFOX_MARK"
      sed "s|^Exec=|Exec=env __EGL_VENDOR_LIBRARY_FILENAMES=$MESA_EGL |" "$FIREFOX_DESKTOP"; } > "$FIREFOX_OVERRIDE"
  fi
fi
# SUPER+W and terminals start it by name, not through the entry: a firefox command
# that does the same, where it's found before Firefox's own (prime-run firefox still
# gets the NVIDIA GPU)
before_usr_bin() {
  local IFS=: d
  for d in $PATH; do
    [[ "$d" == "$1" ]] && return 0
    [[ "$d" == /usr/bin ]] && return 1
  done
  return 1
}
if [[ -n "$other" && -x "$FIREFOX_BIN" && -f "$MESA_EGL" ]] && before_usr_bin "$(dirname "$FIREFOX_WRAPPER")"; then
  if [[ -e "$FIREFOX_WRAPPER" ]] && ! grep -qxF "$FIREFOX_MARK" "$FIREFOX_WRAPPER"; then
    warn "$FIREFOX_WRAPPER is your own: left alone (Firefox from SUPER+W may keep the NVIDIA GPU awake)"
  else
    mkdir -p "$(dirname "$FIREFOX_WRAPPER")"
    cat > "$FIREFOX_WRAPPER" <<EOF
#!/bin/sh
$FIREFOX_MARK
[ "\${__NV_PRIME_RENDER_OFFLOAD:-}" = 1 ] || export __EGL_VENDOR_LIBRARY_FILENAMES=$MESA_EGL
exec $FIREFOX_BIN "\$@"
EOF
    chmod 755 "$FIREFOX_WRAPPER"
  fi
fi

if [[ -n "$other" ]]; then
  say "done. Log out and in again: from then on Hyprland and the login screen run on the"
  say "  integrated GPU, and the NVIDIA one"
  say "  is off whenever nothing uses it, and on for the apps that do."
  say "  Run an app on it: prime-run <app>.  See what it's doing: nvidia/install.sh --status"
fi
[[ -d /sys/module/nvidia ]] || say "restart the computer to load NVIDIA's driver"
