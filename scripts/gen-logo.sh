#!/usr/bin/env bash
#
# Turns a source icon into the monochrome splash logo.
#
#   ./scripts/gen-logo.sh path/to/source.png
#
# The splash page is dark (#14181e panel), so the icon is exported as white
# line art on a transparent background: the source's dark strokes become white,
# everything lighter (fills, white areas, background) becomes transparent.
#
# Two explicit steps instead of one pipeline: build a grayscale mask of the
# strokes, then composite plain white through it. Chaining the steps makes the
# result easy to reason about when swapping in different artwork.
set -euo pipefail

cd "$(dirname "$0")/.."

SRC="${1:?usage: gen-logo.sh <source.png>}"
OUT="stage-kiosk/overlay/usr/local/share/kiosk/logo.png"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Adjust these three numbers for a different source image:
#   -crop        removes surrounding padding / a watermark strip
#   -level 42%,62%  brightness band treated as "stroke"
#   -blur/-level    thickens the strokes slightly so they survive downscaling
magick "$SRC" \
	-crop 269x252+0+0 +repage \
	-colorspace gray -negate \
	-level 42%,62% \
	-blur 0x0.8 -level 45%,55% \
	-background black -gravity center -extent 264x264 \
	-resize 256x256 \
	"$TMP/mask.png"

magick -size 256x256 xc:white "$TMP/mask.png" \
	-alpha off -compose copy-opacity -composite \
	-strip -define png:compression-level=9 \
	"$OUT"

magick identify -format '%f %wx%h %[channels] %B bytes\n' "$OUT"
