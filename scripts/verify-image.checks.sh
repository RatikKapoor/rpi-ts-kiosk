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
	/usr/local/share/kiosk/splash.html /usr/local/share/kiosk/logo.png; do
	exists "$ROOT$f" "$f"
done
for f in kiosk-session kiosk-splash.py kiosk-tailscale-up kiosk-watchdog; do
	[ -x "$ROOT/usr/local/bin/$f" ] && ok "$f is executable" || fail "$f is not executable"
done
contains "$ROOT/etc/kiosk/site.env" '^KIOSK_URL=' "site.env defines KIOSK_URL"
[ -s "$ROOT/etc/kiosk/site.env" ] || fail "site.env is empty"
contains "$ROOT/usr/local/share/kiosk/splash.html" 'src="/logo.png"' "splash page references the logo"
contains "$ROOT/usr/local/bin/kiosk-splash.py" '"/logo.png"' "splash server serves the logo"

echo ">> runtime packages"
for bin in /usr/bin/sway /usr/bin/chromium /usr/bin/tailscale /usr/sbin/seatd /usr/bin/python3 \
	/usr/sbin/iw /usr/bin/wtype /usr/bin/cec-ctl; do
	exists "$ROOT$bin" "$bin"
done
[ -e "$ROOT/usr/bin/cage" ] && fail "cage is still installed alongside sway" || ok "no leftover cage";

echo ">> HDMI-CEC"
for bin in kiosk-tv kiosk-cec kiosk-cec-device kiosk-cdp; do
	[ -x "$ROOT/usr/local/bin/$bin" ] && ok "$bin is executable" || fail "$bin missing or not executable"
done
exists "$ROOT/usr/local/share/kiosk/menu.html" "on-screen menu page"
contains "$ROOT/usr/local/bin/kiosk-cec" 'USER_CONTROL_PRESSED' "cec bridge parses remote presses"
contains "$ROOT/usr/local/bin/kiosk-cec" 'wait-for-msgs' "cec bridge uses the unprivileged receive path"
# The menu can restart the kiosk and power the device off, so the sudo rule has
# to be exactly the three commands and 0440.
SUDO="$ROOT/etc/sudoers.d/kiosk-menu"
exists "$SUDO" "menu sudoers rule"
mode_is "$SUDO" "440" "menu sudoers rule permissions"
contains "$SUDO" 'NOPASSWD: /usr/bin/systemctl restart kiosk\.service, /usr/sbin/reboot, /usr/sbin/poweroff' \
	"sudoers rule is limited to the three menu actions"
contains "$ROOT/etc/kiosk/kiosk.env" '^KIOSK_DEVICE_SCALE_FACTOR=[0-9.]+' \
	"chromium device scale factor is configurable"

echo ">> kiosk session"
contains "$ROOT/usr/local/bin/kiosk-session" 'sway' "kiosk-session starts sway"
contains "$ROOT/usr/local/bin/kiosk-session" 'WAYLAND_DISPLAY' "kiosk-session passes the Wayland display to chromium"
# The watchdog must look for the compositor that is actually running: a stale
# check restarts the whole kiosk every few minutes, forever.
contains "$ROOT/usr/local/bin/kiosk-watchdog" 'pgrep -x sway' "watchdog looks for sway"
if grep -qE 'pgrep -x cage' "$ROOT/usr/local/bin/kiosk-watchdog"; then
	fail "watchdog still looks for cage; it would restart the kiosk every 3 minutes"
else
	ok "watchdog has no stale compositor check"
fi
exists "$ROOT/etc/kiosk/sway.conf" "compositor config"
contains "$ROOT/etc/kiosk/kiosk.env" '^KIOSK_CURSOR_HIDE_MS=[0-9]+' "cursor idle-hide is configurable"
if grep -qE '^--use-gl=egl' "$ROOT/etc/kiosk/kiosk.env"; then
	fail "kiosk.env still forces --use-gl=egl (breaks the GPU process on Chromium 156)"
else
	ok "no --use-gl=egl flag"
fi
# Chromium writes its profile and crash database into $HOME; it dies at startup
# if the account does not own it.
KIOSK_UID_EXPECTED="$(awk -F: '$1 == "kiosk" {print $3}' "$ROOT/etc/passwd")"
KIOSK_UID_HOME="$(stat -c '%u' "$ROOT/var/lib/kiosk" 2>/dev/null || echo missing)"
[ "$KIOSK_UID_HOME" = "$KIOSK_UID_EXPECTED" ] && ok "kiosk home is owned by kiosk (uid $KIOSK_UID_HOME)" \
	|| fail "kiosk home owned by uid ${KIOSK_UID_HOME}, expected ${KIOSK_UID_EXPECTED:-?} (chromium cannot write its profile)"

echo ">> network"
NM_DIR="$ROOT/etc/NetworkManager/system-connections"
shopt -s nullglob
WIFI_PROFILES=("$NM_DIR"/rpi-kiosk-wifi-*.nmconnection)
shopt -u nullglob
if [ "${#WIFI_PROFILES[@]}" -eq 0 ]; then
	fail "no wifi profile installed"
else
	ok "${#WIFI_PROFILES[@]} wifi profile(s) installed"
fi
for profile in "${WIFI_PROFILES[@]}"; do
	name="$(basename "$profile")"
	mode_is "$profile" "600" "$name permissions"
	contains "$profile" 'key-mgmt=wpa-psk' "$name uses WPA-PSK"
	contains "$profile" 'autoconnect=true' "$name autoconnects"
	contains "$profile" '^ssid=.+' "$name has an SSID"
done
# The first listed network must win when several are in range.
if [ "${#WIFI_PROFILES[@]}" -gt 1 ]; then	priorities=()
	for profile in "${WIFI_PROFILES[@]}"; do
		priorities+=("$(sed -n 's/^autoconnect-priority=//p' "$profile")")
	done
	sorted=($(printf '%s\n' "${priorities[@]}" | sort -rn))
	if [ "${priorities[*]}" = "${sorted[*]}" ]; then
		ok "wifi priorities descend with the configured order (${priorities[*]})"
	else
		fail "wifi priorities do not follow the .env order (${priorities[*]})"
	fi
fi

# No leftovers from an earlier build: they would autoconnect with a stale key.
shopt -s nullglob
ALL_PROFILES=("$NM_DIR"/*.nmconnection)
shopt -u nullglob
if [ "${#ALL_PROFILES[@]}" -eq "${#WIFI_PROFILES[@]}" ]; then
	ok "no stale wifi profiles"
else
	fail "$((${#ALL_PROFILES[@]} - ${#WIFI_PROFILES[@]})) stale profile(s) in $NM_DIR"
fi

# Per-network regulatory domain, when configured.
if [ -s "$ROOT/etc/kiosk/wifi-regdom" ]; then
	mode_is "$ROOT/etc/NetworkManager/dispatcher.d/50-kiosk-regdom" "755" \
		"regulatory domain dispatcher is executable"
	contains "$ROOT/etc/kiosk/wifi-regdom" '^rpi-kiosk-wifi-[0-9]+[[:space:]]+[A-Z][A-Z]$' \
		"regulatory domain map is well formed"
fi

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
for unit in kiosk.service kiosk-splash.service kiosk-tailscale-up.service kiosk-cec.service \
	seatd.service ssh.service tailscaled.service; do
	[ -L "$WANTS/$unit" ] && ok "$unit enabled" || fail "$unit not enabled"
done
for unit in kiosk-watchdog.timer kiosk-nightly.timer kiosk-power.timer; do
	[ -L "$TIMERS/$unit" ] && ok "$unit enabled" || fail "$unit not enabled"
done
[ -L "$ROOT/etc/systemd/system/shutdown.target.wants/kiosk-health-shutdown.service" ] \
	&& ok "clean-shutdown marker enabled" || fail "kiosk-health-shutdown.service not enabled"
[ -x "$ROOT/usr/local/bin/kiosk-health-log" ] \
	&& ok "health log tool present" || fail "kiosk-health-log missing"
# The splash must wait for a trusted clock: a Pi has no RTC, and the NTP jump
# tears down the tailnet path under any WebRTC stream on the page.
contains "$ROOT/usr/local/bin/kiosk-splash.py" 'CLOCK_SYNC_FLAG' \
	"splash waits for NTP before redirecting"

contains "$ROOT/etc/systemd/system/kiosk-nightly.timer" 'OnCalendar=\*-\*-\* [0-9][0-9]:[0-9][0-9]:00' \
	"nightly timer has a schedule"

echo ">> boot behaviour"
contains "$ROOT/etc/systemd/system/kiosk.service" '^After=kiosk-splash\.service$' \
	"kiosk paints without waiting for the network"
DEFAULT_TARGET="$(readlink "$ROOT/etc/systemd/system/default.target" 2>/dev/null || true)"
case "${DEFAULT_TARGET##*/}" in
	multi-user.target) ok "boots to multi-user.target" ;;
	*) fail "default target is ${DEFAULT_TARGET:-unset}" ;;
esac
if [ -e "$WANTS/getty@tty1.service" ] || [ -e "$ROOT/etc/systemd/system/getty.target.wants/getty@tty1.service" ]; then
	fail "getty@tty1 is still enabled (it would fight sway for the console)"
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
TZ_NAME="$(cat "$ROOT/etc/timezone" 2>/dev/null || true)"
TZ_TARGET="$(readlink "$ROOT/etc/localtime" 2>/dev/null || true)"
case "$TZ_TARGET" in
	*/zoneinfo/"$TZ_NAME") ok "timezone is $TZ_NAME (localtime matches)" ;;
	*) fail "timezone inconsistent: /etc/timezone=$TZ_NAME localtime=${TZ_TARGET:-unset}" ;;
esac
[ ! -e "$ROOT/etc/systemd/system/multi-user.target.wants/userconfig.service" ] \
	&& ok "no first-boot wizard" || fail "first-boot wizard unit is enabled"

echo
printf '>> %s passed, %s failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ] || exit 1
