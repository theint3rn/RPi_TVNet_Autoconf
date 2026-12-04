#!/usr/bin/env bash
# =============================================================================
# tvnet-setup.sh — Turn a Raspberry Pi (Debian / Raspberry Pi OS "trixie")
# into a Wi-Fi access point named "TVNet" whose clients' traffic is sent
# entirely through a Tailscale exit node.
#
#   TV / streaming box ──Wi-Fi "TVNet"──▶ Pi (wlan0) ──tailscale0──▶ exit node ──▶ Internet
#                                              │
#                                     eth0 (uplink, carries the
#                                     encrypted WireGuard tunnel only)
#
# Fully headless: normally run on first boot by tvnet-firstboot.service
# (installed onto the SD card by prepare-sd.sh). It waits for internet and a
# correct clock, then installs and configures everything. On failure systemd
# retries every 60 s; once it succeeds it never runs again.
#
# What it does:
#   * installs hostapd, dnsmasq, nftables, tailscale, unattended-upgrades, ...
#   * creates the TVNet WPA2 access point on wlan0 with DHCP + DNS
#   * logs the Pi into Tailscale (auth key) and selects an exit node
#   * NATs TVNet traffic onto tailscale0, clamps TCP MSS for the tunnel MTU
#   * kill switch: TVNet traffic can ONLY leave via tailscale0 (never eth0)
#   * enables automatic security updates (Debian, Raspberry Pi, Tailscale)
#
# Config is read from the first of:
#   $CONFIG_FILE, /boot/firmware/tvnet/tvnet.conf, /boot/tvnet/tvnet.conf,
#   /etc/tvnet/tvnet.conf, <script dir>/tvnet.conf
# A config found on the boot partition is copied to /etc/tvnet/tvnet.conf
# (root-only) and removed from the boot partition after a successful run.
#
# Manual use:  sudo ./tvnet-setup.sh [-c /path/to/tvnet.conf]
# Exit codes:  0 ok, 1 error (retried by systemd), 3 fatal config error (not retried)
# =============================================================================
set -euo pipefail

LOG_FILE=/var/log/tvnet-setup.log
STATE_DIR=/var/lib/tvnet
DONE_MARKER=$STATE_DIR/setup-done
ETC_DIR=/etc/tvnet
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
log()   { printf '\n==> [%(%F %T)T] %s\n' -1 "$*"; }
warn()  { printf 'WARN: %s\n' "$*" >&2; }
die()   { printf 'ERROR: %s\n' "$*" >&2; exit 1; }      # retried by systemd
fatal() { printf 'FATAL: %s\n' "$*" >&2; exit 3; }      # config problem; not retried

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
          -o DPkg::Lock::Timeout=600)

# Retry a command N times with a delay (apt locks, flaky first-boot network).
retry() {
  local tries=$1 delay=$2; shift 2
  local n=1
  until "$@"; do
    (( n >= tries )) && return 1
    warn "'$*' failed (attempt $n/$tries); retrying in ${delay}s"
    sleep "$delay"; n=$((n + 1))
  done
}

[[ $EUID -eq 0 ]] || { echo "Run as root." >&2; exit 3; }
install -d -m 0700 "$ETC_DIR" "$STATE_DIR"
touch "$LOG_FILE"; chmod 0600 "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

# ----------------------------------------------------------------------------
# Config
# ----------------------------------------------------------------------------
CONFIG_FILE="${CONFIG_FILE:-}"
while getopts ":c:h" opt; do
  case "$opt" in
    c) CONFIG_FILE="$OPTARG" ;;
    h) sed -n '2,33p' "$0"; exit 0 ;;
    *) echo "Unknown option -$OPTARG" >&2; exit 3 ;;
  esac
done

BOOT_TVNET_DIR=""
for d in /boot/firmware/tvnet /boot/tvnet; do
  [[ -f "$d/tvnet.conf" ]] && { BOOT_TVNET_DIR="$d"; break; }
done

if [[ -z "$CONFIG_FILE" ]]; then
  if [[ -n "$BOOT_TVNET_DIR" ]]; then
    # Strip Windows line endings (file may have been edited in Notepad).
    tr -d '\r' <"$BOOT_TVNET_DIR/tvnet.conf" >"$ETC_DIR/tvnet.conf"
    chmod 0600 "$ETC_DIR/tvnet.conf"
    CONFIG_FILE="$ETC_DIR/tvnet.conf"
  elif [[ -f "$ETC_DIR/tvnet.conf" ]]; then
    CONFIG_FILE="$ETC_DIR/tvnet.conf"
  elif [[ -f "$SCRIPT_DIR/tvnet.conf" ]]; then
    CONFIG_FILE="$SCRIPT_DIR/tvnet.conf"
  fi
fi
if [[ -n "$CONFIG_FILE" ]]; then
  [[ -f "$CONFIG_FILE" ]] || fatal "Config file '$CONFIG_FILE' not found."
  # shellcheck source=/dev/null
  . "$CONFIG_FILE"
fi

# Public SSH keys (one per line, authorized_keys format). A copy on the boot
# partition takes precedence and is saved to /etc/tvnet/ssh-keys.
SSH_KEYS_FILE=""
for f in /boot/firmware/tvnet/ssh-keys /boot/tvnet/ssh-keys; do
  if [[ -f "$f" ]]; then
    tr -d '\r' <"$f" >"$ETC_DIR/ssh-keys"; chmod 0644 "$ETC_DIR/ssh-keys"
    break
  fi
done
if [[ -f "$ETC_DIR/ssh-keys" ]]; then
  SSH_KEYS_FILE="$ETC_DIR/ssh-keys"
elif [[ -f "$SCRIPT_DIR/ssh-keys" ]]; then
  SSH_KEYS_FILE="$SCRIPT_DIR/ssh-keys"
fi

TVNET_SSID="${TVNET_SSID:-TVNet}"
TVNET_PASS="${TVNET_PASS:-}"                 # 8–63 chars; generated if empty
WIFI_COUNTRY="${WIFI_COUNTRY:-US}"           # ISO 3166 two-letter code (legally required)
WIFI_BAND="${WIFI_BAND:-2.4}"                # 2.4 or 5
WIFI_CHANNEL="${WIFI_CHANNEL:-}"             # default: 6 (2.4 GHz) / 36 (5 GHz)

WLAN_IF="${WLAN_IF:-wlan0}"                  # interface that hosts TVNet
UPLINK_IF="${UPLINK_IF:-eth0}"               # interface with internet access

TVNET_ADDR="${TVNET_ADDR:-192.168.50.1}"
TVNET_PREFIX="${TVNET_PREFIX:-24}"
TVNET_SUBNET="${TVNET_SUBNET:-192.168.50.0/24}"
DHCP_START="${DHCP_START:-192.168.50.100}"
DHCP_END="${DHCP_END:-192.168.50.200}"
DHCP_LEASE="${DHCP_LEASE:-12h}"
DNS_UPSTREAMS="${DNS_UPSTREAMS:-1.1.1.1 9.9.9.9}"

TS_AUTHKEY="${TS_AUTHKEY:-}"                 # strongly recommended for headless setup
TS_HOSTNAME="${TS_HOSTNAME:-$(hostname)}"
TS_TAGS="${TS_TAGS-tag:tvnet}"               # tags advertised at login (comma-separated); "" = untagged
EXIT_NODE="${EXIT_NODE:-}"                   # name / 100.x IP; empty = first available
EXIT_NODE_WAIT="${EXIT_NODE_WAIT:-1800}"     # seconds to wait for the exit node to appear

ENABLE_SSH="${ENABLE_SSH:-true}"             # true = install + enable OpenSSH; false = leave as the image has it
TAILSCALE_SSH="${TAILSCALE_SSH:-false}"      # true = Tailscale SSH on the tailnet IP (auth via tailnet policy)
SSH_USER="${SSH_USER:-}"                     # who gets the ssh-keys; empty = UID 1000 user, or create "tvnet"
SSH_DISABLE_PASSWORD="${SSH_DISABLE_PASSWORD:-false}"  # true = key-only OpenSSH (only applied if keys were installed)

AUTO_REBOOT="${AUTO_REBOOT:-true}"
AUTO_REBOOT_TIME="${AUTO_REBOOT_TIME:-04:00}"

INTERNET_CHECK_URL="${INTERNET_CHECK_URL:-http://deb.debian.org/debian/}"
TIME_SYNC_WAIT="${TIME_SYNC_WAIT:-600}"      # seconds to wait for NTP before carrying on
FORCE="${FORCE:-0}"                          # 1 = allow wlan0 to be the current uplink

# ----------------------------------------------------------------------------
# 0. Validate config (fatal = not retried)
# ----------------------------------------------------------------------------
validate_config() {
  log "Validating configuration (${CONFIG_FILE:-defaults only})"
  # shellcheck source=/dev/null
  . /etc/os-release
  OS_CODENAME="${VERSION_CODENAME:-trixie}"
  [[ "$OS_CODENAME" == "trixie" ]] || warn "This script targets Debian trixie; detected '$OS_CODENAME'."

  [[ "$WIFI_COUNTRY" =~ ^[A-Z]{2}$ ]] || fatal "WIFI_COUNTRY must be a two-letter uppercase code, got '$WIFI_COUNTRY'."
  [[ "$WIFI_BAND" == "2.4" || "$WIFI_BAND" == "5" ]] || fatal "WIFI_BAND must be 2.4 or 5."
  local b
  for b in ENABLE_SSH TAILSCALE_SSH SSH_DISABLE_PASSWORD AUTO_REBOOT; do
    [[ "${!b}" == "true" || "${!b}" == "false" ]] || fatal "$b must be true or false, got '${!b}'."
  done
  if [[ -n "$SSH_USER" ]]; then
    [[ "$SSH_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || fatal "SSH_USER '$SSH_USER' is not a valid username."
  fi

  if [[ -z "$TVNET_PASS" ]]; then
    # Generate once and persist, so retries/re-runs keep the same password.
    local passfile="$STATE_DIR/generated-wifi-pass"
    if [[ ! -s "$passfile" ]]; then
      ( umask 077; tr -dc 'A-HJ-NP-Za-km-z2-9' </dev/urandom | head -c 16 >"$passfile" || true )
    fi
    TVNET_PASS="$(cat "$passfile")"
    GENERATED_PASS=1
  fi
  (( ${#TVNET_PASS} >= 8 && ${#TVNET_PASS} <= 63 )) || fatal "TVNET_PASS must be 8–63 characters."
  [[ "$TVNET_PASS" != *$'\n'* ]] || fatal "TVNET_PASS must not contain newlines."

  if [[ -z "$WIFI_CHANNEL" ]]; then
    if [[ "$WIFI_BAND" == "5" ]]; then WIFI_CHANNEL=36; else WIFI_CHANNEL=6; fi
  fi

  [[ -z "$TS_AUTHKEY" ]] && warn "No TS_AUTHKEY set: the Tailscale login URL will be written to $LOG_FILE and the journal; setup waits until someone opens it."
  if [[ -n "$TS_TAGS" ]]; then
    [[ "$TS_TAGS" =~ ^tag:[A-Za-z0-9-]+(,tag:[A-Za-z0-9-]+)*$ ]] \
      || fatal "TS_TAGS must look like 'tag:tvnet' or 'tag:a,tag:b', got '$TS_TAGS'."
  elif [[ "$TS_AUTHKEY" == tskey-client-* ]]; then
    fatal "An OAuth client secret (tskey-client-...) needs TS_TAGS to be set."
  fi

  # wlan0 can take a moment to appear on first boot.
  local i
  for i in $(seq 1 30); do [[ -d "/sys/class/net/$WLAN_IF" ]] && break; sleep 2; done
  [[ -d "/sys/class/net/$WLAN_IF" ]] || fatal "Wireless interface '$WLAN_IF' not found."
}

# ----------------------------------------------------------------------------
# 1. Wait for internet + correct clock (Pi has no RTC; apt/TLS need real time)
# ----------------------------------------------------------------------------
wait_for_internet() {
  log "Waiting for internet access ($INTERNET_CHECK_URL)"
  local n=0
  until curl -fsS --max-time 10 -o /dev/null "$INTERNET_CHECK_URL" 2>/dev/null; do
    (( n % 6 == 0 )) && echo "  still waiting for internet... ($((n * 10))s; routes: $(ip -4 route show default | tr '\n' ' '))"
    n=$((n + 1)); sleep 10
  done
  echo "  internet is up."

  # Make sure the Pi is not using wlan0 as its own uplink — we're about to
  # turn it into an access point, which would cut the Pi off.
  local via
  via="$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'dev \K\S+' || true)"
  if [[ "$via" == "$WLAN_IF" && "$FORCE" != "1" ]]; then
    fatal "The Pi reaches the internet via $WLAN_IF. Plug in $UPLINK_IF (Ethernet) — $WLAN_IF becomes the TVNet access point. (Set FORCE=1 to override.)"
  fi
  [[ "$via" == "$UPLINK_IF" ]] || warn "Internet is via '$via', not '$UPLINK_IF'."
}

wait_for_time_sync() {
  log "Waiting for clock sync (up to ${TIME_SYNC_WAIT}s)"
  systemctl enable --now systemd-timesyncd.service 2>/dev/null || true
  local waited=0
  until [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]]; do
    if (( waited >= TIME_SYNC_WAIT )); then
      warn "Clock not NTP-synchronised after ${TIME_SYNC_WAIT}s (now: $(date)). Continuing anyway."
      return 0
    fi
    sleep 5; waited=$((waited + 5))
  done
  echo "  clock synchronised: $(date)"
}

# ----------------------------------------------------------------------------
# SSH access (run early so you can log in over the LAN while setup waits,
# and again after packages are installed)
# ----------------------------------------------------------------------------
resolve_ssh_user() {
  if [[ -z "$SSH_USER" ]]; then
    SSH_USER="$(getent passwd 1000 | cut -d: -f1 || true)"
    [[ -n "$SSH_USER" ]] || SSH_USER=tvnet
  fi
  if ! id "$SSH_USER" >/dev/null 2>&1; then
    echo "  creating user '$SSH_USER' (SSH-key login only, passwordless sudo)"
    useradd -m -s /bin/bash -G sudo "$SSH_USER"
    usermod -p '*' "$SSH_USER"   # no password, but not "locked" (so key login works)
    echo "$SSH_USER ALL=(ALL) NOPASSWD: ALL" >"/etc/sudoers.d/010-tvnet-$SSH_USER"
    chmod 0440 "/etc/sudoers.d/010-tvnet-$SSH_USER"
  fi
}

install_ssh_keys() {
  SSH_KEYS_INSTALLED=0
  if [[ -z "$SSH_KEYS_FILE" ]]; then
    echo "  no ssh-keys file found; not adding any keys"
    return 0
  fi
  resolve_ssh_user
  local home group ak line added=0 skipped=0
  home="$(getent passwd "$SSH_USER" | cut -d: -f6)"
  group="$(id -gn "$SSH_USER")"
  ak="$home/.ssh/authorized_keys"
  install -d -m 0700 -o "$SSH_USER" -g "$group" "$home/.ssh"
  touch "$ak"

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line//[[:space:]]/}" || "$line" == \#* ]] && continue
    if command -v ssh-keygen >/dev/null 2>&1 \
       && ! ssh-keygen -l -f /dev/stdin <<<"$line" >/dev/null 2>&1; then
      warn "Skipping invalid SSH key line: ${line:0:50}..."
      skipped=$((skipped + 1)); continue
    fi
    if ! grep -qxF -- "$line" "$ak"; then
      echo "$line" >>"$ak"; added=$((added + 1))
    fi
  done <"$SSH_KEYS_FILE"

  chown "$SSH_USER:$group" "$ak"; chmod 0600 "$ak"
  SSH_KEYS_INSTALLED="$(grep -cvE '^[[:space:]]*(#|$)' "$ak" || true)"
  echo "  $SSH_USER: $added key(s) added, $skipped skipped, $SSH_KEYS_INSTALLED total in $ak"
}

configure_ssh() {
  log "Configuring SSH access"
  install_ssh_keys

  if [[ "$ENABLE_SSH" == "true" ]]; then
    if dpkg -s openssh-server >/dev/null 2>&1; then
      systemctl enable --now ssh.service || warn "could not start ssh.service"
    else
      echo "  openssh-server not installed yet; it will be installed with the other packages"
    fi
  fi

  local dropin=/etc/ssh/sshd_config.d/10-tvnet.conf
  if [[ "$SSH_DISABLE_PASSWORD" == "true" ]] && [[ -d /etc/ssh/sshd_config.d ]]; then
    if (( SSH_KEYS_INSTALLED > 0 )); then
      printf '# Managed by tvnet-setup.sh\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' >"$dropin"
      if sshd -t 2>/dev/null; then
        systemctl reload ssh.service 2>/dev/null || true
        echo "  password login disabled (keys only)"
      else
        rm -f "$dropin"; warn "sshd config test failed; left password login unchanged"
      fi
    else
      warn "SSH_DISABLE_PASSWORD=true but no SSH keys are installed — leaving password login enabled so you aren't locked out."
    fi
  elif [[ "$SSH_DISABLE_PASSWORD" == "false" ]]; then
    rm -f "$dropin"
  fi
}

# ----------------------------------------------------------------------------
# 2. Packages
# ----------------------------------------------------------------------------
install_packages() {
  log "Installing base packages"
  local extra=()
  [[ "$ENABLE_SSH" == "true" ]] && extra+=(openssh-server)
  retry 10 30 apt-get "${APT_OPTS[@]}" update
  retry 5 30 apt-get install "${APT_OPTS[@]}" \
    ca-certificates curl gnupg iproute2 iw rfkill \
    hostapd dnsmasq nftables \
    unattended-upgrades apt-listchanges "${extra[@]}"
}

install_tailscale() {
  log "Installing Tailscale from pkgs.tailscale.com"
  install -d -m 0755 /usr/share/keyrings
  retry 10 15 curl -fsSL "https://pkgs.tailscale.com/stable/debian/${OS_CODENAME}.noarmor.gpg" \
    -o /usr/share/keyrings/tailscale-archive-keyring.gpg
  retry 10 15 curl -fsSL "https://pkgs.tailscale.com/stable/debian/${OS_CODENAME}.tailscale-keyring.list" \
    -o /etc/apt/sources.list.d/tailscale.list
  retry 10 30 apt-get "${APT_OPTS[@]}" update
  retry 5 30 apt-get install "${APT_OPTS[@]}" tailscale
  systemctl enable --now tailscaled
}

# ----------------------------------------------------------------------------
# 3. Unattended upgrades
# ----------------------------------------------------------------------------
configure_unattended_upgrades() {
  log "Configuring unattended-upgrades"
  cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF

  # Lists in apt.conf files are additive, so this extends Debian's defaults
  # (which already cover Debian security/updates) instead of replacing them.
  cat >/etc/apt/apt.conf.d/52tvnet-unattended-upgrades <<EOF
// Managed by tvnet-setup.sh
Unattended-Upgrade::Origins-Pattern {
        "origin=Raspberry Pi Foundation,codename=\${distro_codename},label=Raspberry Pi Foundation";
        "origin=Tailscale";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "${AUTO_REBOOT}";
Unattended-Upgrade::Automatic-Reboot-Time "${AUTO_REBOOT_TIME}";
EOF
  systemctl enable --now unattended-upgrades.service
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
}

# ----------------------------------------------------------------------------
# 4. Wi-Fi regulatory domain
# ----------------------------------------------------------------------------
configure_wifi_country() {
  log "Setting Wi-Fi country to $WIFI_COUNTRY"
  if command -v raspi-config >/dev/null 2>&1; then
    raspi-config nonint do_wifi_country "$WIFI_COUNTRY" || warn "raspi-config could not set country"
  fi
  echo "options cfg80211 ieee80211_regdom=$WIFI_COUNTRY" >/etc/modprobe.d/tvnet-cfg80211.conf
  iw reg set "$WIFI_COUNTRY" || true
  rfkill unblock wlan || true
}

# ----------------------------------------------------------------------------
# 5. Hand wlan0 over to hostapd (keep NetworkManager / wpa_supplicant off it)
# ----------------------------------------------------------------------------
release_wlan_interface() {
  log "Releasing $WLAN_IF from other network managers"
  if systemctl is-active --quiet NetworkManager 2>/dev/null; then
    install -d /etc/NetworkManager/conf.d
    cat >/etc/NetworkManager/conf.d/99-tvnet-unmanaged.conf <<EOF
# Managed by tvnet-setup.sh — hostapd owns $WLAN_IF
[keyfile]
unmanaged-devices=interface-name:$WLAN_IF
EOF
    systemctl reload NetworkManager || systemctl restart NetworkManager
    sleep 2
  fi
  systemctl disable --now "wpa_supplicant@${WLAN_IF}.service" 2>/dev/null || true
  if [[ -f /etc/dhcpcd.conf ]] && ! grep -q "denyinterfaces $WLAN_IF" /etc/dhcpcd.conf; then
    printf '\n# tvnet-setup.sh\ndenyinterfaces %s\n' "$WLAN_IF" >>/etc/dhcpcd.conf
  fi
}

# ----------------------------------------------------------------------------
# 6. Kernel settings
# ----------------------------------------------------------------------------
configure_sysctl() {
  log "Enabling IPv4 forwarding"
  cat >/etc/sysctl.d/99-tvnet.conf <<EOF
# Managed by tvnet-setup.sh
net.ipv4.ip_forward = 1
# TVNet is IPv4-only: no IPv6 on the AP interface, so nothing can leak around the tunnel.
net.ipv6.conf.${WLAN_IF}.disable_ipv6 = 1
EOF
  sysctl --system >/dev/null
}

# ----------------------------------------------------------------------------
# 7. Firewall / NAT / kill switch (own nft table, never flushes Tailscale's rules)
# ----------------------------------------------------------------------------
configure_firewall() {
  log "Writing nftables rules"
  install -d -m 0755 "$ETC_DIR"
  cat >"$ETC_DIR/tvnet.nft" <<EOF
#!/usr/sbin/nft -f
# Managed by tvnet-setup.sh. Loaded by tvnet-network.service.
# Only this table is replaced; Tailscale's own tables are left untouched.

table inet tvnet
delete table inet tvnet

table inet tvnet {
    chain input {
        type filter hook input priority filter; policy accept;
        iifname "$WLAN_IF" ct state established,related accept
        iifname "$WLAN_IF" udp dport { 53, 67 } accept
        iifname "$WLAN_IF" tcp dport 53 accept
        iifname "$WLAN_IF" icmp type echo-request accept
        # TVNet clients may not reach anything else on the Pi (e.g. SSH)
        iifname "$WLAN_IF" drop
    }

    chain forward {
        type filter hook forward priority filter - 10; policy accept;

        # Tailscale MTU is 1280 → clamp TCP MSS (1280 - 40) so streams don't stall
        iifname "$WLAN_IF" oifname "tailscale0" tcp flags syn / syn,rst tcp option maxseg size set 1240
        iifname "tailscale0" oifname "$WLAN_IF" tcp flags syn / syn,rst tcp option maxseg size set 1240

        iifname "$WLAN_IF" oifname "tailscale0" meta nfproto ipv4 accept
        iifname "tailscale0" oifname "$WLAN_IF" ct state established,related accept

        # Kill switch: anything else to/from TVNet (e.g. straight out $UPLINK_IF) is dropped
        iifname "$WLAN_IF" drop
        oifname "$WLAN_IF" drop
    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr $TVNET_SUBNET oifname "tailscale0" masquerade
    }
}
EOF
  chmod 0644 "$ETC_DIR/tvnet.nft"

  cat >/usr/local/sbin/tvnet-network-up <<EOF
#!/bin/sh
# Managed by tvnet-setup.sh
set -e
rfkill unblock wlan 2>/dev/null || true
iw reg set $WIFI_COUNTRY 2>/dev/null || true
ip addr replace $TVNET_ADDR/$TVNET_PREFIX dev $WLAN_IF
# Tailscale's exit-node routing table (52) would otherwise send replies for
# TVNet clients back into the tunnel. Make the local subnet use the main table.
while ip rule del priority 5200 2>/dev/null; do :; done
ip rule add to $TVNET_SUBNET lookup main priority 5200
nft -f $ETC_DIR/tvnet.nft
EOF
  chmod 0755 /usr/local/sbin/tvnet-network-up

  cat >/etc/systemd/system/tvnet-network.service <<EOF
# Managed by tvnet-setup.sh
[Unit]
Description=TVNet interface address, routing rule and firewall
Wants=sys-subsystem-net-devices-${WLAN_IF}.device
After=sys-subsystem-net-devices-${WLAN_IF}.device nftables.service NetworkManager.service
Before=hostapd.service dnsmasq.service tailscaled.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/tvnet-network-up

[Install]
WantedBy=multi-user.target
EOF
}

# ----------------------------------------------------------------------------
# 8. Access point (hostapd)
# ----------------------------------------------------------------------------
configure_hostapd() {
  log "Configuring hostapd for SSID '$TVNET_SSID' ($WIFI_BAND GHz, channel $WIFI_CHANNEL)"
  local band_cfg
  if [[ "$WIFI_BAND" == "5" ]]; then
    band_cfg=$'hw_mode=a\nieee80211n=1\nieee80211ac=1'
  else
    band_cfg=$'hw_mode=g\nieee80211n=1'
  fi

  install -d -m 0755 /etc/hostapd
  ( umask 077
    cat >/etc/hostapd/hostapd.conf <<EOF
# Managed by tvnet-setup.sh
interface=$WLAN_IF
driver=nl80211
ssid=$TVNET_SSID
utf8_ssid=1
country_code=$WIFI_COUNTRY
ieee80211d=1
$band_cfg
channel=$WIFI_CHANNEL
wmm_enabled=1
auth_algs=1
ignore_broadcast_ssid=0
macaddr_acl=0
wpa=2
wpa_key_mgmt=WPA-PSK
rsn_pairwise=CCMP
wpa_passphrase=$TVNET_PASS
EOF
  )
  chmod 0600 /etc/hostapd/hostapd.conf

  if [[ -f /etc/default/hostapd ]]; then
    sed -i 's|^#\?DAEMON_CONF=.*|DAEMON_CONF="/etc/hostapd/hostapd.conf"|' /etc/default/hostapd
  fi

  install -d /etc/systemd/system/hostapd.service.d
  cat >/etc/systemd/system/hostapd.service.d/tvnet.conf <<'EOF'
# Managed by tvnet-setup.sh
[Unit]
Requires=tvnet-network.service
After=tvnet-network.service

[Service]
Restart=on-failure
RestartSec=5
EOF
}

# ----------------------------------------------------------------------------
# 9. DHCP + DNS (dnsmasq, bound to TVNet only)
# ----------------------------------------------------------------------------
configure_dnsmasq() {
  log "Configuring dnsmasq (DHCP $DHCP_START–$DHCP_END)"
  {
    echo "# Managed by tvnet-setup.sh"
    echo "interface=$WLAN_IF"
    echo "except-interface=lo"
    echo "bind-dynamic"
    echo "domain-needed"
    echo "bogus-priv"
    echo "no-resolv"
    for s in $DNS_UPSTREAMS; do echo "server=$s"; done
    echo "cache-size=1000"
    echo "dhcp-range=$DHCP_START,$DHCP_END,255.255.255.0,$DHCP_LEASE"
    echo "dhcp-option=option:router,$TVNET_ADDR"
    echo "dhcp-option=option:dns-server,$TVNET_ADDR"
    echo "dhcp-authoritative"
  } >/etc/dnsmasq.d/tvnet.conf

  # Stop Debian's dnsmasq from also becoming the Pi's own system resolver.
  if [[ -f /etc/default/dnsmasq ]]; then
    if grep -q '^#\?DNSMASQ_EXCEPT=' /etc/default/dnsmasq; then
      sed -i 's|^#\?DNSMASQ_EXCEPT=.*|DNSMASQ_EXCEPT="lo"|' /etc/default/dnsmasq
    else
      echo 'DNSMASQ_EXCEPT="lo"' >>/etc/default/dnsmasq
    fi
  fi

  install -d /etc/systemd/system/dnsmasq.service.d
  cat >/etc/systemd/system/dnsmasq.service.d/tvnet.conf <<'EOF'
# Managed by tvnet-setup.sh
[Unit]
After=tvnet-network.service hostapd.service
Wants=tvnet-network.service

[Service]
Restart=on-failure
RestartSec=5
EOF
}

# ----------------------------------------------------------------------------
# 10. Start the access point
# ----------------------------------------------------------------------------
start_services() {
  log "Starting TVNet services"
  systemctl daemon-reload
  systemctl unmask hostapd.service 2>/dev/null || true
  systemctl enable tvnet-network.service hostapd.service dnsmasq.service
  systemctl restart tvnet-network.service
  systemctl restart hostapd.service
  systemctl restart dnsmasq.service
}

# ----------------------------------------------------------------------------
# 11. Tailscale login + exit node
# ----------------------------------------------------------------------------
pick_exit_node() {
  # First online exit node from `tailscale exit-node list` (columns: IP HOSTNAME ...).
  tailscale exit-node list 2>/dev/null \
    | awk '$1 ~ /^100\./ && $0 !~ /offline/ {print $1; exit}'
}

configure_tailscale() {
  log "Bringing up Tailscale"
  if tailscale status >/dev/null 2>&1; then
    echo "  already logged in."
    if [[ -n "$TS_TAGS" ]] && ! tailscale status --json 2>/dev/null | tr -d ' \n' | grep -q "\"Tags\":\[[^]]*\"${TS_TAGS%%,*}\""; then
      warn "This Pi is already logged in without $TS_TAGS. To re-tag it: sudo tailscale up --advertise-tags=$TS_TAGS --force-reauth (or tag it in the admin console)."
    fi
  else
    local up_args=(--hostname="$TS_HOSTNAME" --accept-routes=false)
    # Tagged devices are owned by the tailnet, not a user, so their node key
    # doesn't expire (no 180-day re-login on a headless box).
    [[ -n "$TS_TAGS" ]] && up_args+=(--advertise-tags="$TS_TAGS")
    if [[ -n "$TS_AUTHKEY" ]]; then
      local key="$TS_AUTHKEY"
      # OAuth client secrets mint a key on the fly; ask for a permanent,
      # pre-approved device (they need tags, which we pass above).
      if [[ "$key" == tskey-client-* && "$key" != *\?* ]]; then
        key+="?ephemeral=false&preauthorized=true"
      fi
      if [[ "$key" == tskey-client-* ]]; then echo "  logging in with an OAuth client secret"; else echo "  logging in with an auth key"; fi
      [[ -n "$TS_TAGS" ]] && echo "  advertising tags: $TS_TAGS"
      retry 10 30 tailscale up "${up_args[@]}" --auth-key="$key" \
        || die "tailscale up failed. If the error mentions tags, add \"tagOwners\": {\"${TS_TAGS%%,*}\": [\"autogroup:admin\"]} to your tailnet policy, or create the auth key with that tag."
    else
      echo "  No auth key: open the login URL below (also in $LOG_FILE). Waiting..."
      tailscale up "${up_args[@]}"
    fi
  fi

  log "Tailscale SSH: $TAILSCALE_SSH"
  tailscale set --ssh="$TAILSCALE_SSH"

  log "Selecting exit node (waiting up to ${EXIT_NODE_WAIT}s for it to be online)"
  local waited=0 target="$EXIT_NODE"
  while :; do
    if [[ -z "$EXIT_NODE" ]]; then
      target="$(pick_exit_node || true)"
    fi
    if [[ -n "$target" ]] && tailscale set --exit-node="$target" --exit-node-allow-lan-access=true; then
      EXIT_NODE="$target"
      echo "  using exit node: $EXIT_NODE"
      break
    fi
    (( waited >= EXIT_NODE_WAIT )) && die "Exit node '${EXIT_NODE:-<any>}' not available. Check it is online and approved as an exit node."
    (( waited % 60 == 0 )) && { echo "  exit node not available yet; known exit nodes:"; tailscale exit-node list 2>&1 | sed 's/^/    /'; }
    sleep 15; waited=$((waited + 15))
  done
  systemctl restart tvnet-network.service
}

# ----------------------------------------------------------------------------
# 12. Status helper, verification, cleanup
# ----------------------------------------------------------------------------
install_status_helper() {
  cat >/usr/local/bin/tvnet-status <<EOF
#!/bin/sh
# Managed by tvnet-setup.sh — quick health check for TVNet
echo "== services =="
for s in tvnet-firstboot tvnet-network hostapd dnsmasq tailscaled ssh; do
  printf '  %-16s %s\n' "\$s" "\$(systemctl is-active \$s)"
done
[ -f $DONE_MARKER ] && echo "  setup completed: \$(cat $DONE_MARKER)" || echo "  setup NOT completed — see $LOG_FILE"
echo "== tailscale =="
tailscale status --peers=false 2>/dev/null || tailscale status
echo "== exit nodes (selected one is marked) =="
tailscale exit-node list 2>/dev/null
echo "== TVNet clients (DHCP leases) =="
cat /var/lib/misc/dnsmasq.leases 2>/dev/null || echo "  (none)"
echo "== associated stations =="
iw dev $WLAN_IF station dump 2>/dev/null | grep -E '^Station' || echo "  (none)"
echo "== public IP as seen through the tunnel =="
curl -4 -s --max-time 10 https://ifconfig.me || echo "  (unreachable — is the exit node online?)"
echo
EOF
  chmod 0755 /usr/local/bin/tvnet-status
}

verify() {
  log "Verifying"
  local ok=1 s pubip svcs=(tvnet-network hostapd dnsmasq tailscaled)
  [[ "$ENABLE_SSH" == "true" ]] && svcs+=(ssh)
  for s in "${svcs[@]}"; do
    if systemctl is-active --quiet "$s"; then
      echo "  [ok]   $s"
    else
      echo "  [FAIL] $s  (journalctl -u $s)"; ok=0
    fi
  done
  pubip="$(curl -4 -s --max-time 10 https://ifconfig.me || true)"
  if [[ -n "$pubip" ]]; then
    echo "  [ok]   public IP via exit node: $pubip"
  else
    echo "  [FAIL] no internet through the exit node '$EXIT_NODE'"; ok=0
  fi
  (( ok ))
}

finish() {
  date '+%F %T' >"$DONE_MARKER"
  # Secrets no longer needed: drop the auth key, remove config from the
  # world-readable FAT boot partition.
  [[ -f "$ETC_DIR/tvnet.conf" ]] && sed -i 's/^TS_AUTHKEY=.*/TS_AUTHKEY=""/' "$ETC_DIR/tvnet.conf"
  if [[ -n "$BOOT_TVNET_DIR" ]]; then
    rm -f "$BOOT_TVNET_DIR/tvnet.conf"
    if [[ -n "${GENERATED_PASS:-}" ]]; then
      printf 'SSID: %s\nPassword: %s\n' "$TVNET_SSID" "$TVNET_PASS" >"$BOOT_TVNET_DIR/TVNet-wifi-password.txt"
    fi
    echo "Setup completed $(date '+%F %T'). Log: $LOG_FILE on the Pi." >"$BOOT_TVNET_DIR/SETUP-DONE.txt"
  fi
  systemctl disable tvnet-firstboot.service 2>/dev/null || true

  cat <<EOF

=====================================================================
 TVNet is configured.
   SSID      : $TVNET_SSID
   Password  : $TVNET_PASS${GENERATED_PASS:+   (generated — also in $STATE_DIR/generated-wifi-pass)}
   Band/chan : $WIFI_BAND GHz / $WIFI_CHANNEL
   Gateway   : $TVNET_ADDR  (DHCP $DHCP_START–$DHCP_END)
   Exit node : $EXIT_NODE
   SSH       : OpenSSH $([[ "$ENABLE_SSH" == "true" ]] && echo enabled || echo unchanged), Tailscale SSH $TAILSCALE_SSH, ${SSH_KEYS_INSTALLED:-0} key(s) for ${SSH_USER:-<none>}
               ssh ${SSH_USER:-<user>}@$(tailscale ip -4 2>/dev/null | head -n1)   (or ssh ${SSH_USER:-<user>}@$TS_HOSTNAME with MagicDNS)
 All TVNet traffic leaves via tailscale0; if the tunnel is down,
 TVNet clients have no internet (kill switch).
 Health check:  sudo tvnet-status
=====================================================================
EOF
}

main() {
  log "TVNet setup starting"
  validate_config
  configure_ssh            # early: lets you SSH in over the LAN while setup waits
  wait_for_internet
  wait_for_time_sync
  install_packages
  configure_ssh            # again, now that openssh-server is surely installed
  install_tailscale
  configure_unattended_upgrades
  configure_wifi_country
  release_wlan_interface
  configure_sysctl
  configure_firewall
  configure_hostapd
  configure_dnsmasq
  start_services
  configure_tailscale
  install_status_helper
  verify || warn "Some checks failed — see above. Setup is otherwise complete."
  finish
}

main "$@"
