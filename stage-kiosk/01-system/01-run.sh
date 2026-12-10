#!/bin/bash -e
#
# Base system for the kiosk image: unprivileged kiosk account, console
# ownership, and boot timing tweaks.

# ---------------------------------------------------------------------------
# kiosk: the account Chromium and the splash server run as. No password, no
# login shell: it can only be reached through the systemd units that name it.
# ---------------------------------------------------------------------------
install -d -m 0750 "${ROOTFS_DIR}/var/lib/kiosk"

on_chroot << 'EOF'
if ! getent group kiosk >/dev/null; then
	groupadd --system kiosk
fi
if ! getent passwd kiosk >/dev/null; then
	useradd --system --gid kiosk --home-dir /var/lib/kiosk \
		--create-home --shell /usr/sbin/nologin kiosk
fi
# video: seatd grants the DRM device; render: /dev/dri/renderD* (Pi 5 v3d).
for grp in video render audio input; do
	adduser kiosk "$grp"
done

install -d -m 0750 -o kiosk -g kiosk /var/lib/kiosk/chromium

# Boot to a console-less multi-user target; cage takes tty1.
systemctl set-default multi-user.target
systemctl disable getty@tty1.service autovt@tty1.service 2>/dev/null || true
EOF

# Keep the console from blanking while the splash screen is up (KMS takes over
# once cage starts, but the first seconds happen on the framebuffer console).
CMDLINE="${ROOTFS_DIR}/boot/firmware/cmdline.txt"
if [ -f "${CMDLINE}" ] && ! grep -q 'consoleblank=' "${CMDLINE}"; then
	sed -i -e 's/[[:space:]]*$//' -e 's/$/ consoleblank=0/' "${CMDLINE}"
fi

# cage/Chromium write logs we want to keep across a reboot.
install -d -m 0755 "${ROOTFS_DIR}/etc/systemd/journald.conf.d"
