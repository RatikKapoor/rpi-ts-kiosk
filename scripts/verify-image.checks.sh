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
	[ -e "$path" ] && grep -q -- "$pattern" "$path" 2>/dev/null \
		&& ok "$label" || fail "$label ($path lacks '$pattern')"
}

cleanup() {
	mountpoint -q "$ROOT" && umount "$ROOT" || true
	mountpoint -q "$BOOT" && umount "$BOOT" || true
	[ -n "${LOOP:-}" ] && losetup -d "$LOOP" 2>/dev/null || true
}
trap cleanup EXIT

echo ">> attaching $IMG"
LOOP="$(losetup -P --find --show "$IMG")" || { echo "error: losetup failed"; exit 1; }
for _ in $(seq 1 20); do
	[ -e "${LOOP}p2" ] && break
	sleep 0.5
done
[ -e "${LOOP}p2" ] || { echo "error: no p2 on $LOOP"; exit 1; }

mkdir -p "$ROOT" "$BOOT"
mount -o ro "${LOOP}p2" "$ROOT" || { echo "error: cannot mount rootfs"; exit 1; }
mount -o ro "${LOOP}p1" "$BOOT" 2>/dev/null || echo "  (warn) could not mount bootfs"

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
for bin in /usr/bin/cage /usr/bin/chromium /usr/bin/tailscale /usr/bin/seatd /usr/bin/python3; do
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

echo ">> accounts"
grep -q '^kiosk:' "$ROOT/etc/passwd" && ok "kiosk user exists" || fail "kiosk user missing"
grep -qE '^kiosk:.*:/usr/sbin/nologin$' "$ROOT/etc/passwd" \
	&& ok "kiosk user cannot log in" || fail "kiosk user has a login shell"
for grp in video render; do
	awk -F: -v g="$grp" '$1==g && $4 ~ /kiosk/ {found=1} END{exit !found}' "$ROOT/etc/group" \
		&& ok "kiosk is in group $grp" || fail "kiosk is not in group $grp"
done
ADMIN_SHADOW="$(awk -F: '$1!="root" && $3>=1000 && $3<65534 {print $2; exit}' "$ROOT/etc/shadow")"
case "$ADMIN_SHADOW" in
	'' | '!'* | '*'*) fail "admin account has no password set" ;;
	*) ok "admin account has a password hash" ;;
esac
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
[ "$(readlink "$ROOT/etc/systemd/system/default.target")" = "/lib/systemd/system/multi-user.target" ] \
	&& ok "boots to multi-user.target" || fail "default target is not multi-user.target"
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
exists "$BOOT/cmdline.txt" "boot cmdline"
contains "$BOOT/cmdline.txt" 'consoleblank=0' "console blanking disabled"
HOSTNAME_FILE="$(cat "$ROOT/etc/hostname" 2>/dev/null || true)"
[ -n "$HOSTNAME_FILE" ] && ok "hostname is $HOSTNAME_FILE" || fail "hostname not set"
[ ! -e "$ROOT/etc/systemd/system/multi-user.target.wants/userconfig.service" ] \
	&& ok "no first-boot wizard" || fail "first-boot wizard unit is enabled"

echo
printf '>> %s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ] || exit 1
