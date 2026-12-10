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

mkdir -p "$(dirname "$RAW_IMG")"

if [ -n "$COMPRESSED" ]; then
	if [ -f "$RAW_IMG" ] && [ "$RAW_IMG" -nt "$COMPRESSED" ]; then
		echo ">> reusing $RAW_IMG"
	else
		echo ">> decompressing $COMPRESSED"
		xz -dc "$COMPRESSED" > "$RAW_IMG"
	fi
elif [ -n "$PLAIN" ]; then
	echo ">> using $PLAIN"
	RAW_IMG="$PLAIN"
else
	die "no image found in $DEPLOY_DIR — run: make image"
fi

[ "$(uname -s)" = "Linux" ] || docker info >/dev/null 2>&1 || die "Docker is not running"

echo ">> checking $RAW_IMG"
docker run --rm --privileged \
	-v "$(cd "$(dirname "$RAW_IMG")" && pwd)":/img:ro \
	-v "$PWD/scripts":/scripts:ro \
	"$CONTAINER_IMAGE" \
	bash /scripts/verify-image.checks.sh "/img/$(basename "$RAW_IMG")"
