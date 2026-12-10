#!/bin/bash -e
#
# Base system for the kiosk image: unprivileged kiosk account, console
# ownership, and boot timing tweaks.

# ---------------------------------------------------------------------------
# kiosk: the account Chromium and the splash server run as. No password, no
# login shell: it can only be reached through the systemd units that name it.
# ---------------------------------------------------------------------------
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

# The home directory must belong to kiosk: Chromium writes its profile, cache
# and crash database there, and dies at startup if it cannot.
install -d -m 0750 -o kiosk -g kiosk /var/lib/kiosk
install -d -m 0750 -o kiosk -g kiosk /var/lib/kiosk/chromium

# Boot to a console-less multi-user target; the compositor takes tty1.
systemctl set-default multi-user.target
systemctl disable getty@tty1.service autovt@tty1.service 2>/dev/null || true
EOF

# Keep the console from blanking while the splash screen is up (KMS takes over
# once the compositor starts, but the first seconds happen on the framebuffer console).
CMDLINE="${ROOTFS_DIR}/boot/firmware/cmdline.txt"
if [ -f "${CMDLINE}" ]; then
	# consoleblank=0: the display must not blank while the splash page is up.
	# quiet: no kernel messages on the console (they are in the journal); the
	# first visible thing should be the kiosk splash page.
	# logo.nologo: drop the kernel's Raspberry Pi logo.
	for arg in consoleblank=0 quiet logo.nologo; do
		grep -q "\b${arg}\b" "${CMDLINE}" || sed -i -e 's/[[:space:]]*$//' -e "s/\$/ ${arg}/" "${CMDLINE}"
	done
fi

# No firmware rainbow either: the screen stays black until the kiosk splash.
CONFIG_TXT="${ROOTFS_DIR}/boot/firmware/config.txt"
if [ -f "${CONFIG_TXT}" ] && ! grep -q '^disable_splash=1' "${CONFIG_TXT}"; then
	printf '\n# rpi-kiosk: no firmware rainbow; the kiosk splash page is the boot screen\ndisable_splash=1\n' >> "${CONFIG_TXT}"
fi

# Authoritative timezone. pi-gen's stage2 writes it, but its non-interactive
# `dpkg-reconfigure tzdata` restores whatever answer is already in the debconf
# database, so a rebuilt image can silently keep an older timezone. Setting it
# here (last stage) makes the value in .env the source of truth.
if [ -n "${TIMEZONE_DEFAULT:-}" ] && [ -e "${ROOTFS_DIR}/usr/share/zoneinfo/${TIMEZONE_DEFAULT}" ]; then
	echo "${TIMEZONE_DEFAULT}" > "${ROOTFS_DIR}/etc/timezone"
	ln -sf "/usr/share/zoneinfo/${TIMEZONE_DEFAULT}" "${ROOTFS_DIR}/etc/localtime"
else
	echo "warning: TIMEZONE_DEFAULT '${TIMEZONE_DEFAULT:-}' has no /usr/share/zoneinfo entry, leaving the build default" >&2
fi

# sway/Chromium write logs we want to keep across a reboot.
install -d -m 0755 "${ROOTFS_DIR}/etc/systemd/journald.conf.d"
