#!/bin/bash -e
#
# Kiosk runtime: static rootfs overlay, generated site values, unit enablement.

# shellcheck disable=SC1091
. "${STAGE_DIR}/files/site.env"
: "${KIOSK_NIGHTLY_RESTART:=04:00}"

# ---------------------------------------------------------------------------
# Static files (committed under stage-kiosk/overlay/)
# ---------------------------------------------------------------------------
cp -a "${STAGE_DIR}/overlay/." "${ROOTFS_DIR}/"
# overlay/SKIP only marks the directory as "not a pi-gen stage"
rm -f "${ROOTFS_DIR}/SKIP"

# ---------------------------------------------------------------------------
# Deployment values
# ---------------------------------------------------------------------------
install -d -m 0755 "${ROOTFS_DIR}/etc/kiosk"
install -m 0644 -o 0 -g 0 "${STAGE_DIR}/files/site.env" "${ROOTFS_DIR}/etc/kiosk/site.env"

# ---------------------------------------------------------------------------
# Nightly restart at the configured local time
# ---------------------------------------------------------------------------
install -d -m 0755 "${ROOTFS_DIR}/etc/systemd/system"
sed -e "s/__NIGHTLY__/${KIOSK_NIGHTLY_RESTART}/" \
	"${STAGE_DIR}/templates/kiosk-nightly.timer.in" \
	> "${ROOTFS_DIR}/etc/systemd/system/kiosk-nightly.timer"

# ---------------------------------------------------------------------------
# Permissions
# ---------------------------------------------------------------------------
chmod 0755 "${ROOTFS_DIR}"/usr/local/bin/kiosk-*
# sudo reads this directory only when the file is 0440 root:root
install -d -m 0750 "${ROOTFS_DIR}/etc/sudoers.d"
install -m 0440 -o 0 -g 0 "${STAGE_DIR}/overlay/etc/sudoers.d/kiosk-menu" \
	"${ROOTFS_DIR}/etc/sudoers.d/kiosk-menu"
chmod 0644 "${ROOTFS_DIR}/usr/local/share/kiosk/splash.html"
chmod 0644 "${ROOTFS_DIR}"/etc/systemd/system/kiosk-*
chmod 0644 "${ROOTFS_DIR}"/etc/kiosk/kiosk.env
chown -R 0:0 "${ROOTFS_DIR}/usr/local/bin" "${ROOTFS_DIR}/etc/kiosk" \
	"${ROOTFS_DIR}/etc/systemd/system/kiosk-"*

# ---------------------------------------------------------------------------
# Enable
# ---------------------------------------------------------------------------
on_chroot << 'EOF'
systemctl enable seatd.service
systemctl enable kiosk-splash.service
systemctl enable kiosk.service
systemctl enable kiosk-tailscale-up.service
systemctl enable kiosk-watchdog.timer
systemctl enable kiosk-nightly.timer
systemctl enable kiosk-cec.service
visudo -cf /etc/sudoers.d/kiosk-menu
systemctl enable kiosk-health.service
systemctl enable kiosk-health-shutdown.service
systemctl enable kiosk-power.timer
EOF
