#!/usr/bin/env bash
# Build the Nothing Liquid USB image: an Arch live system that opens the
# installer by itself. Needs archiso, and root (mkarchiso does):
#
#   sudo iso/build.sh [OUT_DIR] [WORK_DIR]       defaults: iso/out, iso/work
#
# It starts from archiso's releng profile (what the official Arch ISO is made
# from), so it keeps up with archiso, and adds: the kiosk and the installer
# window (packages.x86_64), the session that opens it (airootfs, zlogin), a copy
# of this repository as committed (the window, the install script, and what
# gets installed), and the Doto font. Downloads go to WORK_DIR, which is removed
# at the end: only the ISO is left in OUT_DIR. On a disk without Unix permissions
# (NTFS, exFAT), WORK_DIR is a temporary ext4 image there instead (sparse, ~5 GB
# used at most), so the build takes no room on the system disk.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "run it with sudo (mkarchiso needs root)"; exit 1; }
command -v mkarchiso >/dev/null || { echo "needs archiso: sudo pacman -S archiso"; exit 1; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
OUT="$(realpath -m "${1:-$HERE/out}")"
WORK="$(realpath -m "${2:-$HERE/work}")"
RELENG=/usr/share/archiso/configs/releng
REPO_URL=https://github.com/shlok-shinde/nothing-liquid.git
DOTO_URL='https://raw.githubusercontent.com/google/fonts/main/ofl/doto/Doto%5BROND%2Cwght%5D.ttf'
PROFILE="$WORK/profile"
say() { printf '\033[1;31m●\033[0m %s\n' "$*"; }

PKG_LINK=/run/nothing-liquid-iso-pkg   # (pacman.conf splits paths at spaces: WORK/pkg by a name without any)
cleanup() {
  rm -f "$PKG_LINK"
  mountpoint -q "$WORK" && umount -R "$WORK"
  rm -rf "$WORK" "$WORK.img"
}
trap cleanup EXIT
cleanup
mkdir -p "$WORK" "$OUT"
case "$(stat -f -c %T "$WORK")" in
  ext2/ext3|btrfs|xfs|tmpfs) ;;
  *) say "$WORK can't hold a Linux system (no Unix permissions there): building in an ext4 image"
     truncate -s 16G "$WORK.img"
     mkfs.ext4 -q -F "$WORK.img"
     mount -o loop "$WORK.img" "$WORK" ;;
esac
mkdir -p "$PROFILE" "$WORK/pkg"
cp -a "$RELENG/." "$PROFILE/"

say "profile: releng + Nothing Liquid"
grep -v '^#' "$HERE/packages.x86_64" | sed '/^$/d' >> "$PROFILE/packages.x86_64"
cp -a "$HERE/airootfs/." "$PROFILE/airootfs/"
cat "$HERE/zlogin" >> "$PROFILE/airootfs/root/.zlogin"
sed -i -e 's|^iso_name=.*|iso_name="nothing-liquid"|' \
       -e 's|^iso_label=.*|iso_label="NL_$(date --date="@${SOURCE_DATE_EPOCH:-$(date +%s)}" +%Y%m)"|' \
       -e 's|^iso_publisher=.*|iso_publisher="Nothing Liquid <https://github.com/shlok-shinde/nothing-liquid>"|' \
       -e 's|^iso_application=.*|iso_application="Nothing Liquid installer"|' \
       -e 's|^file_permissions=(|file_permissions=(\n  ["/usr/local/bin/nothing-liquid-live-session"]="0:0:755"|' \
       "$PROFILE/profiledef.sh"
# A serial console besides the screen: a VM can test the image without a display
echo 'kernel_params_x86_64="console=ttyS0,115200 console=tty0"' >> "$PROFILE/profiledef.sh"
# Boot menus: its name
while IFS= read -r -d '' f; do
  sed -i 's/Arch Linux install medium/Nothing Liquid installer/g' "$f"
done < <(find "$PROFILE/efiboot" "$PROFILE/grub" "$PROFILE/syslinux" -type f \( -name '*.conf' -o -name '*.cfg' \) -print0 2>/dev/null)
# Boot menus: a check of the stick, second in each menu. It is the installer's
# entry plus archiso's checksum=y: before starting, it reads the whole system
# image and compares it with airootfs.sha512. A good copy goes on into the
# installer, a bad one stops at "ERROR: one or more files are corrupted".
CHECK="Check this USB for errors, then install"
for f in "$PROFILE"/efiboot/loader/entries/01-archiso-linux.conf; do
  [[ -f "$f" ]] || continue
  sed -e "s|^title .*|title    $CHECK (%ARCH%, UEFI)|" -e 's|^sort-key .*|sort-key 01b|' \
      -e '/^options / s|$| checksum=y|' "$f" > "${f%/*}/01b-nothing-liquid-check.conf"
done
for f in "$PROFILE"/syslinux/archiso_sys-linux.cfg; do   # BIOS: copy the "arch" LABEL block
  [[ -f "$f" ]] || continue
  awk -v t="$CHECK" '
    { print }
    /^LABEL arch$/ { grab = 1 }
    grab { blk[++n] = $0 }
    grab && /^APPEND / {
      grab = 0; print ""; help = 0
      for (i = 1; i <= n; i++) {
        l = blk[i]
        if (l == "LABEL arch") l = "LABEL archcheck"
        else if (l == "TEXT HELP") { print l; print "Read the whole USB stick and check it for errors first."; print "If it is fine, the installer starts."; help = 1; continue }
        else if (l == "ENDTEXT") help = 0
        else if (help) continue
        else if (l ~ /^MENU LABEL /) l = "MENU LABEL " t " (%ARCH%, BIOS)"
        else if (l ~ /^APPEND /) l = l " checksum=y"
        print l
      }
    }' "$f" > "$f.new" && mv "$f.new" "$f"
done
for f in "$PROFILE"/grub/grub.cfg "$PROFILE"/grub/loopback.cfg; do   # GRUB (loopback boots)
  [[ -f "$f" ]] || continue
  awk -v t="$CHECK" '
    { print }
    /--id .archlinux. \{/ { grab = 1 }
    grab { blk[++n] = $0 }
    grab && /^\}/ {
      grab = 0; print ""
      for (i = 1; i <= n; i++) {
        l = blk[i]
        if (i == 1) { sub(/"[^"]*\(%ARCH%/, "\"" t " (%ARCH%", l); sub(/--id .archlinux./, "--id '\''archlinux-check'\''", l) }
        else if (l ~ /^[ \t]*linux /) l = l " checksum=y"
        print l
      }
    }' "$f" > "$f.new" && mv "$f.new" "$f"
done
# Its downloads in WORK, not in this computer's pacman cache
ln -sfn "$WORK/pkg" "$PKG_LINK"
sed -i "s|^#\?CacheDir.*|CacheDir = $PKG_LINK/|" "$PROFILE/pacman.conf"
grep -q '^CacheDir' "$PROFILE/pacman.conf" || sed -i "/^\[options\]/a CacheDir = $PKG_LINK/" "$PROFILE/pacman.conf"

say "a copy of Nothing Liquid (as committed) for the installer to put on the disk"
repo="$PROFILE/airootfs/usr/share/nothing-liquid/repo"
git() { command git -c safe.directory='*' -c protocol.file.allow=always -c core.logAllRefUpdates=false "$@"; }
# Only what is being released: this branch, and of dots and hyprglass the pinned
# commits with their history. A plain clone would take every branch of the folders
# here along, private ones too, and one without --no-local all of git's storage, with
# stashes and commits that were thrown away.
git clone -q --no-local --single-branch "$ROOT" "$repo"
git -C "$repo" remote set-url origin "$REPO_URL"
git -C "$repo" submodule -q init
for sub in dots hyprglass; do
  git init -q "$repo/$sub"
  git -C "$repo/$sub" remote add origin "$(git -C "$repo" config "submodule.$sub.url")"
  git -C "$repo/$sub" fetch -q --no-tags --update-shallow "$ROOT/$sub" "$(git -C "$repo" rev-parse "HEAD:$sub")"
  git -C "$repo/$sub" checkout -q --detach FETCH_HEAD
  rm -f "$repo/$sub/.git/FETCH_HEAD"   # names the folder here
done
git -C "$repo" submodule -q absorbgitdirs
say "  $(git -C "$repo" log --oneline -1)"

say "the Doto font, for the window's titles"
mkdir -p "$PROFILE/airootfs/usr/share/fonts/nothing-liquid"
curl -fsSL --retry 3 -o "$PROFILE/airootfs/usr/share/fonts/nothing-liquid/Doto.ttf" "$DOTO_URL" \
  || say "  (couldn't download it: the titles fall back to monospace)"

say "building (mkarchiso)"
mkarchiso -v -r -w "$WORK/build" -o "$OUT" "$PROFILE"
chown -R "${SUDO_UID:-0}:${SUDO_GID:-0}" "$OUT"
say "done: $(ls -1t "$OUT"/*.iso | head -1)"
