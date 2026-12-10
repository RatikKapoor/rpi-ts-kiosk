#!/usr/bin/env bash
#
# Renders build inputs from .env:
#   pi-gen/config                      pi-gen build variables
#   stage-kiosk/files/site.env         deployment values read at runtime
#   stage-kiosk/files/rpi-kiosk-wifi-<n>.nmconnection
#   stage-kiosk/files/tailscale.authkey
#
# Fails loudly on missing or malformed values — a kiosk that cannot reach the
# network on first boot is not debuggable without a serial console.
set -euo pipefail

cd "$(dirname "$0")/.."

ENV_FILE="${ENV_FILE:-.env}"
FILES_DIR="stage-kiosk/files"
BUILD_DIR="build"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'warning: %s\n' "$*" >&2; }

[ -f "$ENV_FILE" ] || die "$ENV_FILE not found — run: cp .env.example .env"

# Parse the file instead of sourcing it: values are used verbatim, so a
# passphrase with spaces, quotes or '#' needs no escaping, and nothing in .env
# gets executed.
load_env_file() {
	local file="$1" line key value
	while IFS= read -r line || [ -n "$line" ]; do
		line="${line#"${line%%[![:space:]]*}"}"
		line="${line%$'\r'}"
		case "$line" in '' | '#'*) continue ;; esac
		line="${line#export }"
		case "$line" in *=*) ;; *) continue ;; esac
		key="${line%%=*}"
		value="${line#*=}"
		key="${key%"${key##*[![:space:]]}"}"
		case "$key" in
			[A-Za-z_][A-Za-z0-9_]*) ;;
			*)
				printf 'warning: ignoring unsupported line in %s: %s\n' "$file" "$line" >&2
				continue
				;;
		esac
		case "$value" in
			\'*\') value="${value#\'}" value="${value%\'}" ;;
			\"*\") value="${value#\"}" value="${value%\"}" ;;
			*)
				value="${value%%[[:space:]]#*}"
				value="${value%"${value##*[![:space:]]}"}"
				;;
		esac
		printf -v "$key" '%s' "$value"
	done <"$file"
}

load_env_file "$ENV_FILE"

# --- defaults --------------------------------------------------------------
TARGET_HOSTNAME="${TARGET_HOSTNAME:-rpi-kiosk}"
IMG_NAME="${IMG_NAME:-$TARGET_HOSTNAME}"
ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_PASSWORDLESS_SUDO="${ADMIN_PASSWORDLESS_SUDO:-1}"
WPA_COUNTRY="${WPA_COUNTRY:-}"
LOCALE_DEFAULT="${LOCALE_DEFAULT:-en_US.UTF-8}"
KEYBOARD_KEYMAP="${KEYBOARD_KEYMAP:-us}"
TIMEZONE_DEFAULT="${TIMEZONE_DEFAULT:-UTC}"
TS_HOSTNAME="${TS_HOSTNAME:-$TARGET_HOSTNAME}"
TS_ACCEPT_DNS="${TS_ACCEPT_DNS:-false}"
TS_ACCEPT_ROUTES="${TS_ACCEPT_ROUTES:-false}"
TS_SSH="${TS_SSH:-false}"
KIOSK_FALLBACK_DNS="${KIOSK_FALLBACK_DNS:-1.1.1.1}"
KIOSK_NIGHTLY_RESTART="${KIOSK_NIGHTLY_RESTART:-04:00}"
ROOTFS_READONLY="${ROOTFS_READONLY:-0}"

# --- validation ------------------------------------------------------------
errors=0
need() { [ -n "${!1:-}" ] || { printf 'error: %s is empty (%s)\n' "$1" "$2" >&2; errors=$((errors + 1)); }; }

need SSH_PUBKEY "your SSH public key, e.g. $(printf '%s' "$HOME")/.ssh/id_ed25519.pub"
need KIOSK_URL "the page to display"
need WPA_COUNTRY "2-letter WLAN regulatory domain, e.g. US"
need TARGET_HOSTNAME "device hostname"

# Wi-Fi networks are numbered: WIFI_1_SSID/PSK/COUNTRY/HIDDEN. Lower numbers win
# when several are in range, so list home first.
WIFI_NETWORK_COUNT=0
for i in 1 2 3 4 5 6 7 8; do
	v="WIFI_${i}_SSID"
	ssid="${!v:-}"
	[ -n "$ssid" ] || continue
	WIFI_NETWORK_COUNT=$((WIFI_NETWORK_COUNT + 1))
	v="WIFI_${i}_PSK"
	psk="${!v:-}"
	if [ -z "$psk" ]; then
		printf 'error: WIFI_%s_SSID is set but WIFI_%s_PSK is empty\n' "$i" "$i" >&2
		errors=$((errors + 1))
	elif [ "${#psk}" -lt 8 ] || [ "${#psk}" -gt 63 ]; then
		printf 'error: WIFI_%s_PSK must be 8-63 characters (got %s)\n' "$i" "${#psk}" >&2
		errors=$((errors + 1))
	fi
	v="WIFI_${i}_COUNTRY"
	country="${!v:-}"
	case "$country" in
		'' ) : ;;
		[a-zA-Z][a-zA-Z] ) : ;;
		* ) printf 'error: WIFI_%s_COUNTRY must be a 2-letter code or empty (got %s)\n' "$i" "$country" >&2
		    errors=$((errors + 1)) ;;
	esac
done
[ "$WIFI_NETWORK_COUNT" -gt 0 ] || {
	printf 'error: no Wi-Fi network configured (set WIFI_1_SSID and WIFI_1_PSK)\n' >&2
	errors=$((errors + 1))
}

case "${WPA_COUNTRY:-}" in
	"" ) : ;;
	[a-zA-Z][a-zA-Z] ) WPA_COUNTRY="$(printf '%s' "$WPA_COUNTRY" | tr '[:lower:]' '[:upper:]')" ;;
	* ) printf 'error: WPA_COUNTRY must be a 2-letter code (got %s)\n' "$WPA_COUNTRY" >&2; errors=$((errors + 1)) ;;
esac
case "${KIOSK_URL:-}" in
	http://?*|https://?* ) : ;;
	"" ) : ;;
	* ) printf 'error: KIOSK_URL must start with http:// or https:// (got %s)\n' "$KIOSK_URL" >&2; errors=$((errors + 1)) ;;
esac
case "${SSH_PUBKEY:-}" in
	ssh-*|ecdsa-*|sk-* ) : ;;
	"" ) : ;;
	* ) printf 'error: SSH_PUBKEY does not look like an SSH public key\n' >&2; errors=$((errors + 1)) ;;
esac
[ "$errors" -eq 0 ] || die "$errors invalid value(s) in $ENV_FILE"

# Admin password: only required because pi-gen's non-interactive first boot
# requires one. Generated and recorded once, then reused.
mkdir -p "$BUILD_DIR" "$FILES_DIR"
chmod 700 "$BUILD_DIR"
if [ -z "${ADMIN_PASSWORD:-}" ]; then
	if [ -s "$BUILD_DIR/admin-password" ]; then
		ADMIN_PASSWORD="$(cat "$BUILD_DIR/admin-password")"
	else
		ADMIN_PASSWORD="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
		printf '%s' "$ADMIN_PASSWORD" >"$BUILD_DIR/admin-password"
		chmod 600 "$BUILD_DIR/admin-password"
	fi
fi
case "$ADMIN_PASSWORD" in
	*\'* ) die "ADMIN_PASSWORD must not contain a single quote" ;;
esac

[ -n "${TS_AUTHKEY:-}" ] || warn "TS_AUTHKEY is empty: image will boot to the kiosk without joining the tailnet"

# --- pi-gen/config ---------------------------------------------------------
cat >pi-gen/config <<EOF
# Generated by scripts/gen-config.sh from $ENV_FILE — do not edit.
IMG_NAME=$IMG_NAME
RELEASE=trixie
PI_GEN_RELEASE='rpi-kiosk $(cat VERSION)'
DEPLOY_COMPRESSION=xz
COMPRESSION_LEVEL=3
STAGE_LIST="stage0 stage1 stage2 stage-kiosk"

TARGET_HOSTNAME=$TARGET_HOSTNAME
FIRST_USER_NAME=$ADMIN_USER
FIRST_USER_PASS='$ADMIN_PASSWORD'
DISABLE_FIRST_BOOT_USER_RENAME=1
PASSWORDLESS_SUDO=$ADMIN_PASSWORDLESS_SUDO
ENABLE_SSH=1
PUBKEY_ONLY_SSH=1
PUBKEY_SSH_FIRST_USER='$SSH_PUBKEY'

WPA_COUNTRY=$WPA_COUNTRY
LOCALE_DEFAULT=$LOCALE_DEFAULT
KEYBOARD_KEYMAP=$KEYBOARD_KEYMAP
TIMEZONE_DEFAULT=$TIMEZONE_DEFAULT

# Deterministic boot: no cloud-init, no netplan, no first-boot questions.
ENABLE_CLOUD_INIT=0

# Consumed by stage-kiosk/06-hardening.
export ROOTFS_READONLY=$ROOTFS_READONLY
EOF

# --- runtime configuration (0644, no secrets) ------------------------------
cat >"$FILES_DIR/site.env" <<EOF
# Generated by scripts/gen-config.sh — deployment values.
KIOSK_URL='$KIOSK_URL'
TS_HOSTNAME='$TS_HOSTNAME'
KIOSK_NIGHTLY_RESTART='$KIOSK_NIGHTLY_RESTART'
ROOTFS_READONLY='$ROOTFS_READONLY'
EOF
chmod 644 "$FILES_DIR/site.env"

# --- Wi-Fi profiles ---------------------------------------------------------
# One NetworkManager keyfile per network, with a priority that follows the
# numbering in .env: when both are in range the lower number wins, and NM falls
# through to the next one if activation fails (default autoconnect-retries).
WIFI_SUMMARY=""
rm -f "$FILES_DIR"/rpi-kiosk-wifi-*.nmconnection "$FILES_DIR"/wifi-*.nmconnection "$FILES_DIR"/wifi.nmconnection "$FILES_DIR"/wifi-regdom
for i in 1 2 3 4 5 6 7 8; do
	v="WIFI_${i}_SSID"
	ssid="${!v:-}"
	[ -n "$ssid" ] || continue
	v="WIFI_${i}_PSK"
	psk="${!v:-}"
	v="WIFI_${i}_COUNTRY"
	country="${!v:-}"
	v="WIFI_${i}_HIDDEN"
	hidden="${!v:-false}"

	cat >"$FILES_DIR/rpi-kiosk-wifi-${i}.nmconnection" <<EOF
[connection]
id=rpi-kiosk-wifi-${i}
uuid=$(python3 -c 'import uuid; print(uuid.uuid4())')
type=wifi
autoconnect=true
autoconnect-priority=$((100 - i))

[wifi]
mode=infrastructure
ssid=${ssid}
hidden=${hidden}
powersave=2

[wifi-security]
key-mgmt=wpa-psk
psk=${psk}

[ipv4]
method=auto

[ipv6]
method=auto
addr-gen-mode=default
EOF
	chmod 600 "$FILES_DIR/rpi-kiosk-wifi-${i}.nmconnection"

	# Per-network regulatory domain: applied by an NM dispatcher script when
	# this network comes up. Empty means "keep the boot-time WPA_COUNTRY".
	if [ -n "$country" ]; then
		printf 'rpi-kiosk-wifi-%s\t%s\n' "$i" "$(printf '%s' "$country" | tr '[:lower:]' '[:upper:]')" \
			>>"$FILES_DIR/wifi-regdom"
	fi

	WIFI_SUMMARY="${WIFI_SUMMARY}${WIFI_SUMMARY:+, }${i}:${ssid}${country:+ (${country})}"
done
if [ -f "$FILES_DIR/wifi-regdom" ]; then
	chmod 644 "$FILES_DIR/wifi-regdom"
fi

# --- NetworkManager + resolver policy --------------------------------------
# With accept-dns the daemon rewrites /etc/resolv.conf itself; otherwise we
# pin a resolver file that points at the tailnet resolver first (MagicDNS is
# served locally by tailscaled, so this works before the internet is up) and
# falls back to a public resolver.
if [ "$TS_ACCEPT_DNS" = "true" ]; then
	cat >"$FILES_DIR/nm-20-kiosk.conf" <<'EOF'
[connectivity]
uri=
EOF
	rm -f "$FILES_DIR/resolv.conf" "$FILES_DIR/kiosk-resolv.tmpfiles"
else
	cat >"$FILES_DIR/nm-20-kiosk.conf" <<'EOF'
[main]
dns=none

[connectivity]
uri=
EOF
	cat >"$FILES_DIR/resolv.conf" <<EOF
# Managed by rpi-kiosk: NetworkManager runs with dns=none (see
# /etc/NetworkManager/conf.d/20-kiosk.conf), tailscaled runs with
# --accept-dns=false, so this file is the single source of truth.
nameserver 100.100.100.100
nameserver $KIOSK_FALLBACK_DNS
options timeout:2 attempts:1
EOF
	chmod 644 "$FILES_DIR/resolv.conf"
	# systemd-tmpfiles cannot read env files, so the content is inlined here:
	# `f` creates the file at boot, `w` rewrites it if something replaced it.
	RESOLV_INLINE="nameserver 100.100.100.100\\nnameserver ${KIOSK_FALLBACK_DNS}\\noptions timeout:2 attempts:1\\n"
	cat >"$FILES_DIR/kiosk-resolv.tmpfiles" <<EOF
# Generated by scripts/gen-config.sh — pins the kiosk resolver policy at boot.
f /etc/resolv.conf 0644 root root - $RESOLV_INLINE
w /etc/resolv.conf - - - - $RESOLV_INLINE
EOF
	chmod 644 "$FILES_DIR/kiosk-resolv.tmpfiles"
fi
chmod 644 "$FILES_DIR/nm-20-kiosk.conf"

# --- Tailscale auth key ----------------------------------------------------
if [ -n "${TS_AUTHKEY:-}" ]; then
	printf '%s' "$TS_AUTHKEY" >"$FILES_DIR/tailscale.authkey"
	chmod 600 "$FILES_DIR/tailscale.authkey"
else
	: >"$FILES_DIR/tailscale.authkey"
	chmod 600 "$FILES_DIR/tailscale.authkey"
fi

# --- summary ---------------------------------------------------------------
cat <<EOF
config rendered
  hostname    $TARGET_HOSTNAME
  image       $IMG_NAME-trixie-arm64.img.xz
  admin       $ADMIN_USER (ssh key only, password in $BUILD_DIR/admin-password)
  wifi        $WIFI_SUMMARY [boot regdom ${WPA_COUNTRY}]
  tailscale   ${TS_HOSTNAME} (auth key: $([ -n "${TS_AUTHKEY:-}" ] && echo present || echo MISSING))
  kiosk URL   $KIOSK_URL
  nightly     $KIOSK_NIGHTLY_RESTART
EOF
