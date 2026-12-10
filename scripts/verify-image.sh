#!/usr/bin/env bash
#
# Static verification of a built image: decompress it and hand it to
# scripts/verify-image.checks.sh inside a privileged container that loop-mounts
# it and asserts the provisioning landed. Catches the cheap mistakes in a
# minute instead of after flashing an SD card.
set -euo pipefail

cd "$(dirname "$0")/.."

DEPLOY_DIR="${DEPLOY_DIR:-pi-gen/deploy}"
RAW_IMG="${RAW_IMG:-build/verify.img}"
CONTAINER_IMAGE="${CONTAINER_IMAGE:-debian:trixie}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

COMPRESSED="$(ls -t "$DEPLOY_DIR"/*.img.xz 2>/dev/null | head -n1 || true)"
PLAIN="$(ls -t "$DEPLOY_DIR"/*.img 2>/dev/null | head -n1 || true)"
STAMP_FILE="$(dirname "$RAW_IMG")/.verify-image.stamp"

# size + mtime + path: reuses the decompressed copy only while the source image
# is unchanged (a stale copy would silently verify the wrong build).
signature() { printf '%s %s %s' "$(wc -c <"$1")" "$(date -r "$1" +%s)" "$1"; }

mkdir -p "$(dirname "$RAW_IMG")"

if [ -n "$COMPRESSED" ]; then
	if [ -f "$RAW_IMG" ] && [ "$(cat "$STAMP_FILE" 2>/dev/null)" = "$(signature "$COMPRESSED")" ]; then
		echo ">> reusing the decompressed copy of $(basename "$COMPRESSED")"
	else
		echo ">> decompressing $COMPRESSED"
		xz -dc "$COMPRESSED" >"$RAW_IMG"
		signature "$COMPRESSED" >"$STAMP_FILE"
	fi
elif [ -n "$PLAIN" ]; then
	echo ">> using $PLAIN"
	RAW_IMG="$PLAIN"
else
	die "no image found in $DEPLOY_DIR — run: make image"
fi

[ "$(uname -s)" = "Linux" ] || docker info >/dev/null 2>&1 || die "Docker is not running"

# Loop devices are kernel-global in the Docker VM, and a killed container leaves
# its mounts to be torn down after the process exits: detach anything still
# pointing at our scratch image so later runs are not starved of loop nodes.
detach_stale_loops() {
	docker run --rm --privileged "$CONTAINER_IMAGE" bash -s >/dev/null 2>&1 <<'EOS' || true
for n in $(seq 0 31); do
	d="/sys/block/loop$n"
	[ -e "$d" ] || continue
	back=$(cat "$d/loop/backing_file" 2>/dev/null || true)
	case "$back" in
	*/verify.img*)
		[ -e "/dev/loop$n" ] || mknod "/dev/loop$n" b 7 "$n" 2>/dev/null || continue
		umount "/dev/loop$n" 2>/dev/null || true
		losetup -d "/dev/loop$n" 2>/dev/null || true
		;;
	esac
done
EOS
}
trap detach_stale_loops EXIT

echo ">> checking $RAW_IMG"
docker run --rm --privileged \
	-v "$(cd "$(dirname "$RAW_IMG")" && pwd)":/img:ro \
	-v "$PWD/scripts":/scripts:ro \
	"$CONTAINER_IMAGE" \
	bash /scripts/verify-image.checks.sh "/img/$(basename "$RAW_IMG")"
