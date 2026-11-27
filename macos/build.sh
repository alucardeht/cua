#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="$SCRIPT_DIR/cua_macos.swift"
OUT="${1:-$REPO_ROOT/bin/cua}"
TMP_OUT="${OUT}.tmp.$$"

mkdir -p "$(dirname "$OUT")"
trap 'rm -f "$TMP_OUT"' EXIT

swiftc -O -parse-as-library \
  -framework AppKit \
  -framework ApplicationServices \
  -framework CoreGraphics \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework ImageIO \
  -framework QuartzCore \
  -framework ScreenCaptureKit \
  -framework UniformTypeIdentifiers \
  "$SRC" -o "$TMP_OUT"

chmod 755 "$TMP_OUT"
codesign --force --sign - --identifier "com.local.cua" "$TMP_OUT" >/dev/null
mv -f "$TMP_OUT" "$OUT"
echo "Built $OUT"
