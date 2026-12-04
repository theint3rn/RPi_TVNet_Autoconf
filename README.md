# TVNet: headless Raspberry Pi Wi-Fi access point routed through Tailscale

[![ShellCheck](https://github.com/theint3rn/RPi_TVNet_Autoconf/actions/workflows/shellcheck.yml/badge.svg?branch=main)](https://github.com/theint3rn/RPi_TVNet_Autoconf/actions/workflows/shellcheck.yml)
[![License: GPL v3](https://img.shields.io/github/license/theint3rn/RPi_TVNet_Autoconf)](LICENSE)

Flash an SD card, add your settings, and boot the Pi. On first boot it waits for internet, then sets itself up as a Wi-Fi network called **TVNet**. Everything devices on TVNet send goes through a **Tailscale exit node**. You don't need a keyboard, screen or SSH.

```
TV ──Wi-Fi "TVNet"──▶ Pi wlan0 ──▶ tailscale0 ══WireGuard over eth0══▶ exit node ──▶ Internet
```

## Requirements

- A Raspberry Pi with built-in Wi-Fi (3B+, 4, 5, Zero 2 W)
- **Raspberry Pi OS (trixie)**, or plain Debian trixie for Raspberry Pi (see step 3)
- **Ethernet (`eth0`) for the Pi's own internet.** `wlan0` becomes the access point, so it can't also be the uplink. If Raspberry Pi Imager set up Wi-Fi as well, that's fine as long as Ethernet is plugged in; setup stops if the Pi is using Wi-Fi for internet.
- A Tailscale **auth key** (not ephemeral) or an **OAuth client secret** (see [Tailscale tagging](#tailscale-tagging-tagtvnet))
- `tag:tvnet` defined in your tailnet policy's `tagOwners` (one-time change, shown below)
- An **exit node** in your tailnet that is already advertised and approved

## Tailscale tagging (`tag:tvnet`)

The Pi logs in with `--advertise-tags=tag:tvnet`, which makes it a **tagged device**. Tagged devices belong to the tailnet rather than to your user account, so their login **doesn't expire**. Without the tag, the Pi would drop off your tailnet after 180 days.

**One-time policy change:** in the admin console, open **Access controls** and add the following, merging it into any sections that already exist:

```jsonc
"tagOwners": {
  "tag:tvnet": ["autogroup:admin"]
},
// Only needed if you replaced the default allow-all "acls" rule:
"acls": [
  { "action": "accept", "src": ["tag:tvnet"],       "dst": ["autogroup:internet:*"] }, // use the exit node
  { "action": "accept", "src": ["autogroup:admin"], "dst": ["tag:tvnet:22"] }          // SSH to the Pi
],
// Only needed with TAILSCALE_SSH=true (the default ssh rule doesn't cover tagged devices):
"ssh": [
  { "action": "accept", "src": ["autogroup:admin"], "dst": ["tag:tvnet"], "users": ["autogroup:nonroot", "root"] }
]
```

**Which key to use in `TS_AUTHKEY`:**

| | Auth key `tskey-auth-…` | OAuth client secret `tskey-client-…` |
|---|---|---|
| Where to create it | Settings → Keys → Generate auth key (non-ephemeral; you can tag it with `tag:tvnet`) | Settings → OAuth clients, with write scope for **Auth Keys** and tag `tag:tvnet` |
| Expires | After 90 days at most, so the Pi must first boot before then | Never, so one config can set up any number of Pis at any time |
| What the script does | Passes `--advertise-tags=tag:tvnet` | Passes `--advertise-tags`, and adds `?ephemeral=false&preauthorized=true` so the device is permanent and pre-approved |

Set `TS_TAGS` to change the tag, or set `TS_TAGS=""` to log in as yourself. If you log in as yourself, disable key expiry for the Pi in the admin console.

## Setting up the SD card

1. Flash Raspberry Pi OS Lite (trixie) with Raspberry Pi Imager. Imager's options for hostname, user, SSH and Wi-Fi country are worth setting.
2. Create the config and, optionally, your SSH public keys:
   ```bash
   cp tvnet.conf.example tvnet.conf
   nano tvnet.conf     # TS_AUTHKEY, WIFI_COUNTRY, TVNET_PASS, EXIT_NODE, SSH options
   cp ssh-keys.example ssh-keys
   cat ~/.ssh/id_ed25519.pub >> ssh-keys
   ```
3. Re-insert the card and copy the files onto it.

   For Raspberry Pi OS (cloud-init), using only the boot partition (works on Linux and macOS):
   ```bash
   ./prepare-sd.sh /media/$USER/bootfs        # macOS: ./prepare-sd.sh /Volumes/bootfs
   ```
   For plain Debian images, or if you'd rather install straight into the image (Linux only):
   ```bash
   sudo ./prepare-sd.sh /media/$USER/bootfs /media/$USER/rootfs
   ```
4. Put the card in the Pi, plug in Ethernet and power it on.

If you can't run `prepare-sd.sh` (for example on Windows), set it up by hand:
1. Copy `tvnet-setup.sh`, `tvnet-firstboot.service`, `install-firstboot.sh` and your `tvnet.conf` into a `tvnet/` folder on the boot partition.
2. Add this item under `runcmd:` in the boot partition's `user-data` file:
   ```yaml
   runcmd:
     - [ bash, /boot/firmware/tvnet/install-firstboot.sh ]
   ```

## SSH access over the tailnet

Once setup finishes, you can connect from any device on your tailnet:
```bash
ssh <user>@<TS_HOSTNAME>      # or ssh <user>@100.x.y.z if you don't use MagicDNS
```

| Option | Default | What it does |
|---|---|---|
| `ENABLE_SSH` | `true` | Installs and enables OpenSSH. `false` leaves SSH as the image had it. |
| `TAILSCALE_SSH` | `false` | Turns on Tailscale SSH: logins on the tailnet IP are authorised by the `ssh` rules in your tailnet policy, with no keys needed. |
| `SSH_USER` | first user (UID 1000) | The account that gets the keys from `ssh-keys`. If it doesn't exist, it's created with no password and passwordless sudo. |
| `SSH_DISABLE_PASSWORD` | `false` | Makes OpenSSH key-only. This only takes effect if at least one key was installed, so you can't lock yourself out. |

- **SSH keys:** every valid public key in `ssh-keys` is added to `SSH_USER`'s `~/.ssh/authorized_keys`. Keys already there are kept, and lines that aren't valid keys are skipped. `prepare-sd.sh` refuses to copy a file that contains a private key.
- **Early access:** keys are installed and SSH is started *before* setup waits for internet, so you can SSH in over the LAN to watch a slow first boot.
- **To change keys later:** edit `/etc/tvnet/ssh-keys` and run `sudo /usr/local/sbin/tvnet-setup.sh`.

The Pi is tagged `tag:tvnet`, so its login doesn't expire. If you use custom ACLs, or turn on `TAILSCALE_SSH`, add the rules shown in [Tailscale tagging](#tailscale-tagging-tagtvnet).

## What happens on first boot

1. cloud-init (or the rootfs install) enables `tvnet-firstboot.service`.
2. The service waits for internet, checks that internet isn't coming over `wlan0`, and waits for NTP. The Pi has no clock battery, and apt and HTTPS fail if the clock is wrong.
3. It installs packages and Tailscale, configures automatic updates, the access point, DHCP and DNS, and the firewall.
4. It logs in to Tailscale and waits until the exit node is available and selected.
5. It verifies the setup, writes `/var/lib/tvnet/setup-done` and disables itself. It then deletes `tvnet.conf` (which holds the auth key) from the boot partition and writes `tvnet/SETUP-DONE.txt` there. If the Wi-Fi password was generated, it also writes `tvnet/TVNet-wifi-password.txt`.

If a step fails, systemd retries the whole run every 60 seconds; every step is safe to repeat. Configuration errors (bad country code, bad password length, internet only over `wlan0`) stop the service without retrying. Fix `/etc/tvnet/tvnet.conf`, then run `sudo systemctl restart tvnet-firstboot`.

Watch progress over SSH:
```bash
sudo journalctl -fu tvnet-firstboot
```

## What gets configured

| Component | Purpose | Files |
|---|---|---|
| hostapd | WPA2 access point "TVNet" | `/etc/hostapd/hostapd.conf` |
| dnsmasq | DHCP and DNS on TVNet only | `/etc/dnsmasq.d/tvnet.conf` |
| nftables | NAT to `tailscale0`, MSS clamp, kill switch | `/etc/tvnet/tvnet.nft` |
| tvnet-network.service | Sets the wlan0 address, adds the routing rule, loads the firewall at every boot | `/usr/local/sbin/tvnet-network-up` |
| tailscale | Tunnel and exit node (from the official apt repo) | `/etc/apt/sources.list.d/tailscale.list` |
| unattended-upgrades | Automatic updates from Debian, Raspberry Pi and Tailscale, with a reboot at 04:00 if one is needed | `/etc/apt/apt.conf.d/20auto-upgrades`, `52tvnet-unattended-upgrades` |
| sysctl | IPv4 forwarding on; IPv6 off on wlan0 | `/etc/sysctl.d/99-tvnet.conf` |
| NetworkManager | Told to leave wlan0 alone | `/etc/NetworkManager/conf.d/99-tvnet-unmanaged.conf` |

## How the routing works

- With an exit node selected, Tailscale puts a default route into routing table 52. Traffic forwarded from TVNet follows that route into `tailscale0`, and nftables masquerades it behind the Pi's Tailscale IP.
- The rule `ip rule … to 192.168.50.0/24 lookup main priority 5200` keeps replies to TVNet clients on wlan0 instead of sending them back into the tunnel.
- **Kill switch:** the firewall only lets wlan0 forward to `tailscale0`. If Tailscale or the exit node goes down, TVNet loses internet rather than falling back to your local connection.
- TCP MSS is clamped to 1240 to fit Tailscale's 1280-byte MTU. Without this, streaming often stalls.
- TVNet is IPv4 only. TVNet clients can't reach the Pi itself; they only get DHCP, DNS and ping.
- `--exit-node-allow-lan-access` keeps the Pi reachable over SSH on its Ethernet LAN. The Pi's own internet traffic also goes through the exit node.

## Troubleshooting

```bash
sudo tvnet-status                 # services, leases, connected stations, public IP through the tunnel
sudo cat /var/log/tvnet-setup.log
journalctl -u hostapd -u dnsmasq -u tvnet-network -b
sudo nft list table inet tvnet
ip rule; ip route show table 52
```

- **Setup is stuck at "waiting for internet":** check the Ethernet cable and DHCP on your LAN.
- **Setup is stuck at "exit node not available":** check the exit node is online and approved, and that `EXIT_NODE` matches its name.
- **The TVNet network doesn't show up:** check `WIFI_COUNTRY`. Some 5 GHz channels aren't allowed in some countries; try `WIFI_BAND=2.4`.
- **To run setup again:** `sudo rm /var/lib/tvnet/setup-done && sudo systemctl enable --now tvnet-firstboot`, or run `sudo /usr/local/sbin/tvnet-setup.sh` directly.

## License

[GNU General Public License v3.0](LICENSE). Copyright (C) 2026 theint3rn.
