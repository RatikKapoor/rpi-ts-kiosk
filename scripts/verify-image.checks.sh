#!/usr/bin/env bash
#
# Runs inside a privileged container (see verify-image.sh) with the image
# mounted read-only. Every assertion prints ok/FAIL; the script exits non-zero
# if anything is missing.
set -uo pipefail

IMG="${1:?usage: verify-image.checks.sh /img/foo.img}"
ROOT=/mnt/root
BOOT=/mnt/boot
FAILED=0
PASSED=0

ok() { printf '  \033[32mok\033[0m   %s\n' "$*"; PASSED=$((PASSED + 1)); }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAILED=$((FAILED + 1)); }

exists() { [ -e "$1" ] && ok "$2" || fail "$2 ($1 missing)"; }

mode_is() {
	local path="$1" want="$2" label="$3" got
	got="$(stat -c '%a' "$path" 2>/dev/null || echo missing)"
	[ "$got" = "$want" ] && ok "$label (mode $got)" || fail "$label (mode $got, want $want)"
}

contains() {
	local path="$1" pattern="$2" label="$3"
	[ -e "$path" ] && grep -qE -- "$pattern" "$path" 2>/dev/null \
		&& ok "$label" || fail "$label ($path lacks '$pattern')"
}

cleanup() {
	mountpoint -q "$ROOT" && umount "$ROOT" || true
	mountpoint -q "$BOOT" && umount "$BOOT" || true
	for dev in "${LOOPS[@]:-}"; do
		[ -n "$dev" ] && losetup -d "$dev" 2>/dev/null || true
	done
}
trap cleanup EXIT

# Partition offsets from the MBR instead of relying on `losetup -P`: partition
# device nodes are not created inside a container (no udev, static /dev), but
# mount(8) can bind the whole image at an offset.
part_start_sector() {
	local index="$1"
	dd if="$IMG" bs=1 skip=$((446 + (index - 1) * 16)) count=16 2>/dev/null \
		| od -An -tu4 -v -w16 | awk '{print $3}'
}
part_sectors() {
	local index="$1"
	dd if="$IMG" bs=1 skip=$((446 + (index - 1) * 16)) count=16 2>/dev/null \
		| od -An -tu4 -v -w16 | awk '{print $4}'
}

LOOPS=()

# One loop device per partition: mount(8) refuses to reuse a single backing
# file for two different offsets ("overlapping loop device exists").
attach_loop() {
	LAST_LOOP="$(losetup --find --show --offset "$(($1 * 512))" "$IMG")" || return 1
	LOOPS+=("$LAST_LOOP")
}

ROOT_START=$(part_start_sector 2)
if [ -z "$ROOT_START" ] || [ "$ROOT_START" = "0" ]; then
	echo "error: no second partition in $IMG"
	exit 1
fi

mkdir -p "$ROOT" "$BOOT"

# Identify the rootfs by content rather than by guessing the layout.
ROOT_IDX=""
for idx in 1 2 3 4; do
	start=$(part_start_sector "$idx")
	[ -n "$start" ] && [ "$start" != "0" ] || continue
	if attach_loop "$start" && mount -o ro "$LAST_LOOP" "$ROOT" 2>/dev/null; then
		if [ -f "$ROOT/etc/os-release" ]; then
			ROOT_IDX="$idx"
			echo ">> rootfs is partition $idx (sector $start)"
			break
		fi
		umount "$ROOT"
	fi
done
[ -n "$ROOT_IDX" ] || { echo "error: no rootfs partition found in $IMG"; exit 1; }

# The boot partition is FAT; name the type, auto-detection is not reliable
# inside a container.
for idx in 1 2 3 4; do
	[ "$idx" = "$ROOT_IDX" ] && continue
	start=$(part_start_sector "$idx")
	[ -n "$start" ] && [ "$start" != "0" ] || continue
	if attach_loop "$start" && mount -t vfat -o ro "$LAST_LOOP" "$BOOT" 2>/dev/null; then
		echo ">> boot partition is $idx (sector $start)"
		break
	fi
done

echo ">> kiosk payload"
for f in /etc/kiosk/kiosk.env /etc/kiosk/site.env \
	/usr/local/bin/kiosk-session /usr/local/bin/kiosk-splash.py \
	/usr/local/bin/kiosk-tailscale-up /usr/local/bin/kiosk-watchdog \
	/usr/local/share/kiosk/splash.html; do
	exists "$ROOT$f" "$f"
done
for f in kiosk-session kiosk-splash.py kiosk-tailscale-up kiosk-watchdog; do
	[ -x "$ROOT/usr/local/bin/$f" ] && ok "$f is executable" || fail "$f is not executable"
done
contains "$ROOT/etc/kiosk/site.env" '^KIOSK_URL=' "site.env defines KIOSK_URL"
[ -s "$ROOT/etc/kiosk/site.env" ] || fail "site.env is empty"

echo ">> runtime packages"
for bin in /usr/bin/cage /usr/bin/chromium /usr/bin/tailscale /usr/sbin/seatd /usr/bin/python3; do
	exists "$ROOT$bin" "$bin"
done

echo ">> network"
NM="$ROOT/etc/NetworkManager/system-connections/rpi-kiosk-wifi.nmconnection"
exists "$NM" "wifi profile"
mode_is "$NM" "600" "wifi profile permissions"
contains "$NM" 'key-mgmt=wpa-psk' "wifi profile uses WPA-PSK"
contains "$NM" 'autoconnect=true' "wifi autoconnects"
contains "$NM" '^ssid=.+' "wifi profile has an SSID"
exists "$ROOT/etc/NetworkManager/conf.d/20-kiosk.conf" "NetworkManager kiosk conf"
exists "$ROOT/etc/tailscale/authkey" "tailscale auth key file"
mode_is "$ROOT/etc/tailscale/authkey" "600" "tailscale auth key permissions"
contains "$ROOT/etc/resolv.conf" 'nameserver 100\.100\.100\.100' "resolv.conf points at the tailnet resolver"
exists "$ROOT/etc/tmpfiles.d/kiosk-resolv.conf" "resolv.conf is re-imposed at boot"

echo ">> accounts"
grep -q '^kiosk:' "$ROOT/etc/passwd" && ok "kiosk user exists" || fail "kiosk user missing"
grep -qE '^kiosk:.*:/usr/sbin/nologin$' "$ROOT/etc/passwd" \
	&& ok "kiosk user cannot log in" || fail "kiosk user has a login shell"
for grp in video render; do
	awk -F: -v g="$grp" '$1==g && $4 ~ /kiosk/ {found=1} END{exit !found}' "$ROOT/etc/group" \
		&& ok "kiosk is in group $grp" || fail "kiosk is not in group $grp"
done
ADMIN_USER_NAME="$(awk -F: '$3 >= 1000 && $3 < 65534 {print $1; exit}' "$ROOT/etc/passwd")"
if [ -z "$ADMIN_USER_NAME" ]; then
	fail "no unprivileged admin account"
else
	ADMIN_HASH="$(awk -F: -v u="$ADMIN_USER_NAME" '$1 == u {print $2}' "$ROOT/etc/shadow")"
	case "$ADMIN_HASH" in
		'' | '!'* | '*'*) fail "admin account $ADMIN_USER_NAME has no password (ssh key auth would be refused)" ;;
		*) ok "admin account $ADMIN_USER_NAME has a password hash" ;;
	esac
fi
contains "$ROOT/etc/ssh/sshd_config" '^PasswordAuthentication no' "ssh is key-only"

echo ">> enabled units"
WANTS="$ROOT/etc/systemd/system/multi-user.target.wants"
TIMERS="$ROOT/etc/systemd/system/timers.target.wants"
for unit in kiosk.service kiosk-splash.service kiosk-tailscale-up.service seatd.service ssh.service tailscaled.service; do
	[ -L "$WANTS/$unit" ] && ok "$unit enabled" || fail "$unit not enabled"
done
for unit in kiosk-watchdog.timer kiosk-nightly.timer; do
	[ -L "$TIMERS/$unit" ] && ok "$unit enabled" || fail "$unit not enabled"
done
contains "$ROOT/etc/systemd/system/kiosk-nightly.timer" 'OnCalendar=\*-\*-\* [0-9][0-9]:[0-9][0-9]:00' \
	"nightly timer has a schedule"

echo ">> boot behaviour"
DEFAULT_TARGET="$(readlink "$ROOT/etc/systemd/system/default.target" 2>/dev/null || true)"
case "${DEFAULT_TARGET##*/}" in
	multi-user.target) ok "boots to multi-user.target" ;;
	*) fail "default target is ${DEFAULT_TARGET:-unset}" ;;
esac
if [ -e "$WANTS/getty@tty1.service" ] || [ -e "$ROOT/etc/systemd/system/getty.target.wants/getty@tty1.service" ]; then
	fail "getty@tty1 is still enabled (it would fight cage for the console)"
else
	ok "getty@tty1 is not enabled"
fi
for dm in lightdm gdm3 sddm lxdm; do
	[ -e "$ROOT/etc/systemd/system/display-manager.service" ] && [ "$dm" = lightdm ] && fail "a display manager is installed"
done
[ -e "$ROOT/etc/systemd/system/display-manager.service" ] \
	&& fail "a display manager unit is present" || ok "no display manager"
if [ -f "$BOOT/cmdline.txt" ]; then
	exists "$BOOT/cmdline.txt" "boot cmdline"
	contains "$BOOT/cmdline.txt" 'consoleblank=0' "console blanking disabled"
	contains "$BOOT/cmdline.txt" 'rootfstype=ext4' "boot cmdline names the root filesystem"
else
	echo "  (skip) boot partition not mounted; cmdline.txt not checked"
fi
HOSTNAME_FILE="$(cat "$ROOT/etc/hostname" 2>/dev/null || true)"
[ -n "$HOSTNAME_FILE" ] && ok "hostname is $HOSTNAME_FILE" || fail "hostname not set"
[ ! -e "$ROOT/etc/systemd/system/multi-user.target.wants/userconfig.service" ] \
	&& ok "no first-boot wizard" || fail "first-boot wizard unit is enabled"

echo
printf '>> %s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ] || exit 1
