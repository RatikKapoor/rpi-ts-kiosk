#!/bin/bash -e
#
# Hardening: predictable logs, no suspend, hardware watchdog, optional
# read-only root, and the resolver policy chosen by scripts/gen-config.sh.

# Keep a bounded journal so the SD card does not fill up over months of uptime.
install -d -m 0755 "${ROOTFS_DIR}/etc/systemd/journald.conf.d"
cat > "${ROOTFS_DIR}/etc/systemd/journald.conf.d/50-kiosk.conf" << 'EOF'
[Journal]
Storage=persistent
SystemMaxUse=64M
SystemMaxFileSize=8M
RuntimeMaxUse=16M
EOF

# Nothing on this device may suspend: the screen is the point.
on_chroot << 'EOF'
systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target
EOF

# Reboot a wedged board instead of leaving a frozen screen. Harmless if the
# SoC exposes no watchdog (systemd only logs a warning).
install -d -m 0755 "${ROOTFS_DIR}/etc/systemd/system.conf.d"
cat > "${ROOTFS_DIR}/etc/systemd/system.conf.d/50-watchdog.conf" << 'EOF'
[Manager]
RuntimeWatchdogSec=60
RebootWatchdogSec=10min
EOF

# Resolver policy. NetworkManager is told not to touch /etc/resolv.conf
# (dns=none, set in gen-config's nm conf) so tailscaled and NM cannot fight
# over it; we ship a fixed file with the tailnet resolver first, plus a
# tmpfiles entry that re-imposes it on every boot.
if [ -f "${STAGE_DIR}/files/resolv.conf" ]; then
	install -m 0644 -o 0 -g 0 "${STAGE_DIR}/files/resolv.conf" "${ROOTFS_DIR}/etc/resolv.conf"
	install -d -m 0755 "${ROOTFS_DIR}/etc/tmpfiles.d"
	install -m 0644 -o 0 -g 0 "${STAGE_DIR}/files/kiosk-resolv.tmpfiles" \
		"${ROOTFS_DIR}/etc/tmpfiles.d/kiosk-resolv.conf"
fi

# Optional: read-only root via overlayroot (SD card longevity). Explicitly
# opt-in because it also resets the Chromium profile on every boot.
if [ "${ROOTFS_READONLY:-0}" = "1" ]; then
	on_chroot <<- 'EOF'
		apt-get install -y overlayroot
		sed -i -E 's|^overlayroot=.*|overlayroot="tmpfs"|' /etc/overlayroot.conf
	EOF
fi
