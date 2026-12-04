#!/bin/sh
# Runs ON THE PI (from cloud-init runcmd, or by hand) to install and start the
# TVNet first-boot service from the files in the boot partition's tvnet/ folder.
set -e
SRC="$(cd "$(dirname "$0")" && pwd)"

install -m 0755 "$SRC/tvnet-setup.sh" /usr/local/sbin/tvnet-setup.sh
install -m 0644 "$SRC/tvnet-firstboot.service" /etc/systemd/system/tvnet-firstboot.service
# Files on the FAT boot partition may have Windows line endings.
sed -i 's/\r$//' /usr/local/sbin/tvnet-setup.sh /etc/systemd/system/tvnet-firstboot.service

systemctl daemon-reload
systemctl enable tvnet-firstboot.service
# --no-block: don't hold up cloud-init; the service waits for internet itself.
systemctl start --no-block tvnet-firstboot.service
echo "tvnet-firstboot.service installed and started (log: /var/log/tvnet-setup.log)"
