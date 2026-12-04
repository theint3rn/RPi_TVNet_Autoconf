#!/usr/bin/env bash
# =============================================================================
# prepare-sd.sh — Run on your computer after flashing the SD card, so the Pi
# sets up TVNet by itself on first boot.
#
#   ./prepare-sd.sh [-c tvnet.conf] [-k ssh-keys] BOOT_DIR [ROOT_DIR]
#
#   -c        config file (default: ./tvnet.conf)
#   -k        SSH public keys to authorise, one per line (default: ./ssh-keys, optional)
#
#   BOOT_DIR  mounted FAT boot partition ("bootfs"), e.g. /media/$USER/bootfs
#             or /Volumes/bootfs on macOS
#   ROOT_DIR  optional: mounted ext4 root partition ("rootfs"), Linux only,
#             needs sudo. Installs the service straight into the image.
#
# Without ROOT_DIR, the cloud-init "user-data" file in BOOT_DIR is given a
# runcmd entry that installs the service on first boot. Raspberry Pi OS
# trixie images use cloud-init, including ones customised with Raspberry Pi
# Imager. Plain Debian images don't have cloud-init, so pass ROOT_DIR for those.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF="$SCRIPT_DIR/tvnet.conf"
KEYS="$SCRIPT_DIR/ssh-keys"     # public keys to authorise (optional)
PI_BOOT=/boot/firmware          # where the boot partition is mounted on the Pi
MARK="tvnet/install-firstboot.sh"

usage() { sed -n '2,20p' "$0"; exit "${1:-0}"; }
die()   { echo "ERROR: $*" >&2; exit 1; }

while getopts ":c:k:h" opt; do
  case "$opt" in
    c) CONF="$OPTARG" ;;
    k) KEYS="$OPTARG"; [[ -f "$KEYS" ]] || die "SSH keys file '$KEYS' not found." ;;
    h) usage 0 ;;
    *) usage 2 ;;
  esac
done
shift $((OPTIND - 1))
[[ $# -ge 1 && $# -le 2 ]] || usage 2
BOOT_DIR="${1%/}"
ROOT_DIR="${2:-}"; ROOT_DIR="${ROOT_DIR%/}"

[[ -d "$BOOT_DIR" ]] || die "Boot partition '$BOOT_DIR' not found."
[[ -f "$BOOT_DIR/config.txt" || -f "$BOOT_DIR/cmdline.txt" ]] \
  || die "'$BOOT_DIR' doesn't look like a Raspberry Pi boot partition (no config.txt/cmdline.txt)."
[[ -f "$CONF" ]] || die "Config '$CONF' not found. Copy tvnet.conf.example to tvnet.conf and edit it first."

# Sanity-check the config before it goes on the card.
# shellcheck source=/dev/null
( . "$CONF"
  [[ -n "${TS_AUTHKEY:-}" ]] || echo "WARN: TS_AUTHKEY is empty. A headless Pi can't finish setup until someone opens the login URL from its log." >&2
  [[ -n "${WIFI_COUNTRY:-}" ]] || echo "WARN: WIFI_COUNTRY not set, defaulting to US." >&2
  [[ -z "${TVNET_PASS:-}" || ( ${#TVNET_PASS} -ge 8 && ${#TVNET_PASS} -le 63 ) ]] || { echo "ERROR: TVNET_PASS must be 8-63 characters." >&2; exit 1; }
)

echo "==> Copying TVNet files to $BOOT_DIR/tvnet/"
mkdir -p "$BOOT_DIR/tvnet"
cp "$SCRIPT_DIR/tvnet-setup.sh" "$SCRIPT_DIR/tvnet-firstboot.service" \
   "$SCRIPT_DIR/install-firstboot.sh" "$BOOT_DIR/tvnet/"
cp "$CONF" "$BOOT_DIR/tvnet/tvnet.conf"
rm -f "$BOOT_DIR/tvnet/SETUP-DONE.txt" "$BOOT_DIR/tvnet/TVNet-wifi-password.txt"

if [[ -f "$KEYS" ]]; then
  nkeys="$(grep -cvE '^[[:space:]]*(#|$)' "$KEYS" || true)"
  if grep -qE 'PRIVATE KEY' "$KEYS"; then
    die "'$KEYS' contains a PRIVATE key. Only put public keys (*.pub) in it."
  fi
  cp "$KEYS" "$BOOT_DIR/tvnet/ssh-keys"
  echo "==> Copied ssh-keys ($nkeys key line(s)) from $KEYS"
else
  rm -f "$BOOT_DIR/tvnet/ssh-keys"
  echo "==> No ssh-keys file ($KEYS); no SSH keys will be added"
fi

if [[ -n "$ROOT_DIR" ]]; then
  # ---- rootfs mode: install the service directly into the image ----
  [[ -d "$ROOT_DIR/etc/systemd/system" ]] || die "'$ROOT_DIR' doesn't look like a root filesystem."
  [[ $EUID -eq 0 ]] || die "Writing to the root partition needs root: sudo $0 $*"
  echo "==> Installing tvnet-firstboot.service into $ROOT_DIR"
  install -D -m 0755 "$SCRIPT_DIR/tvnet-setup.sh" "$ROOT_DIR/usr/local/sbin/tvnet-setup.sh"
  install -m 0644 "$SCRIPT_DIR/tvnet-firstboot.service" "$ROOT_DIR/etc/systemd/system/tvnet-firstboot.service"
  mkdir -p "$ROOT_DIR/etc/systemd/system/multi-user.target.wants"
  ln -sf /etc/systemd/system/tvnet-firstboot.service \
    "$ROOT_DIR/etc/systemd/system/multi-user.target.wants/tvnet-firstboot.service"
  rm -f "$ROOT_DIR/var/lib/tvnet/setup-done"
else
  # ---- cloud-init mode: add a runcmd entry to user-data ----
  UD="$BOOT_DIR/user-data"
  RUNCMD="[ bash, $PI_BOOT/$MARK ]"
  if [[ ! -f "$UD" ]]; then
    echo "WARN: no user-data found; creating one. This only works if the image has cloud-init" >&2
    echo "      (Raspberry Pi OS trixie does). Otherwise re-run with the rootfs path." >&2
    printf '#cloud-config\nruncmd:\n  - %s\n' "$RUNCMD" >"$UD"
  elif grep -qF "$MARK" "$UD"; then
    echo "==> user-data already runs TVNet setup; leaving it alone"
  else
    cp "$UD" "$UD.tvnet.bak"
    tr -d '\r' <"$UD.tvnet.bak" >"$UD"
    if grep -qE '^runcmd:[[:space:]]*$' "$UD"; then
      # Insert as the first item of the existing runcmd list, matching its indentation.
      # awk prints "|<indent>" if it finds an item (indent may legitimately be empty).
      indent="$(awk '/^runcmd:[[:space:]]*$/ {f=1; next}
                     f && /^[[:space:]]*-/ {match($0, /^[[:space:]]*/); printf "|%s", substr($0, 1, RLENGTH); exit}
                     f && /^[^[:space:]#]/ {exit}' "$UD")"
      if [[ "$indent" == "|"* ]]; then indent="${indent#|}"; else indent="  "; fi
      awk -v item="${indent}- ${RUNCMD}" '{print} /^runcmd:[[:space:]]*$/ {print item}' "$UD" >"$UD.tmp"
      mv "$UD.tmp" "$UD"
    elif grep -qE '^runcmd:' "$UD"; then
      die "user-data has an inline 'runcmd:' value I can't safely edit. Add this item to it by hand: - $RUNCMD"
    else
      printf '\nruncmd:\n  - %s\n' "$RUNCMD" >>"$UD"
    fi
    echo "==> Added TVNet runcmd to $UD (backup: user-data.tvnet.bak)"
  fi
fi

sync
cat <<EOF

Done. Put the card in the Pi, connect Ethernet, and power it on.
Setup runs by itself: it waits for internet, then takes about 5-15 minutes.
  - Progress: ssh in and run  sudo journalctl -fu tvnet-firstboot   (or check /var/log/tvnet-setup.log)
  - When it's finished, the boot partition gets tvnet/SETUP-DONE.txt, and
    tvnet/TVNet-wifi-password.txt if the Wi-Fi password was generated.
  - The TVNet Wi-Fi network appears partway through setup. TVNet devices
    only get internet once the exit node has been selected.
EOF
