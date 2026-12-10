#!/bin/bash -e
#
# Tailscale: install the auth key (if one was provided at build time) and make
# sure the daemon starts on boot. Joining the tailnet itself happens in
# kiosk-tailscale-up.service, so a slow or missing network does not block boot.

install -d -m 0755 "${ROOTFS_DIR}/etc/tailscale"
install -m 0600 -o 0 -g 0 "${STAGE_DIR}/files/tailscale.authkey" \
	"${ROOTFS_DIR}/etc/tailscale/authkey"

install -d -m 0755 "${ROOTFS_DIR}/var/lib/tailscale"

on_chroot << 'EOF'
systemctl enable tailscaled.service
EOF
