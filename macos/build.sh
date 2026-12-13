#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SOURCES_DIR="$SCRIPT_DIR/Sources"
SCHEMA_JSON="$REPO_ROOT/schema.json"
SCHEMA_SWIFT="$SOURCES_DIR/SchemaEmbedded.swift"
OUT="${1:-$REPO_ROOT/bin/cua}"
TMP_OUT="${OUT}.tmp.$$"

mkdir -p "$(dirname "$OUT")"
trap 'rm -f "$TMP_OUT"' EXIT

if [ -f "$SCHEMA_JSON" ]; then
  python3 - "$SCHEMA_JSON" "$SCHEMA_SWIFT" << 'PYEOF'
import json
import pathlib
import sys

schema_path = pathlib.Path(sys.argv[1])
out_path = pathlib.Path(sys.argv[2])
schema_obj = json.loads(schema_path.read_text(encoding="utf-8"))
canonical = json.dumps(schema_obj, ensure_ascii=False, separators=(",", ":"))
content = (
    "// Auto-generated from schema.json by build.sh — do not edit manually.\n"
    "import Foundation\n\n"
    "let embeddedMCPToolsSchemaJSON = #\"\"\"\n"
    f"{canonical}\n"
    "\"\"\"#\n\n"
    "let mcpToolsSchema: [[String: Any]] = {\n"
    "    guard let data = embeddedMCPToolsSchemaJSON.data(using: .utf8),\n"
    "          let parsed = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {\n"
    "        return []\n"
    "    }\n"
    "    return parsed\n"
    "}()\n"
)
if not out_path.is_file() or out_path.read_text(encoding="utf-8") != content:
    out_path.write_text(content, encoding="utf-8")
PYEOF
fi

shopt -s nullglob
SWIFT_FILES=("$SOURCES_DIR"/*.swift)
if [ "${#SWIFT_FILES[@]}" -eq 0 ]; then
  echo "No Swift source files found in $SOURCES_DIR" >&2
  exit 1
fi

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
  "${SWIFT_FILES[@]}" -o "$TMP_OUT"

chmod 755 "$TMP_OUT"
codesign --force --sign - --identifier "com.local.cua" "$TMP_OUT" >/dev/null
mv -f "$TMP_OUT" "$OUT"
echo "Built $OUT"
