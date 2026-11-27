#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$SCRIPT_DIR/bin/cua"
WRITE_CONFIG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --out)
      if [ $# -lt 2 ]; then
        echo "Missing path after --out" >&2
        exit 2
      fi
      OUT="$2"
      shift 2
      ;;
    --write-config)
      if [ $# -lt 2 ]; then
        echo "Missing JSON path after --write-config" >&2
        exit 2
      fi
      WRITE_CONFIG="$2"
      shift 2
      ;;
    -h|--help)
      cat << EOF
Usage: $0 [--out /path/to/cua] [--write-config /path/to/mcp_config.json]

Builds the standalone macOS Swift CUA binary (default: ./bin/cua), runs
--version and --self-check, and optionally merges mcpServers.cua into a
JSON MCP config file.
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Usage: $0 [--out /path/to/cua] [--write-config /path/to/mcp_config.json]" >&2
      exit 2
      ;;
  esac
done

if [ "$(uname -s)" != "Darwin" ]; then
  echo "install.sh targets macOS; on Windows run install.ps1; on Linux use skills/computer-use/scripts/window_cua.py" >&2
  exit 1
fi

"$SCRIPT_DIR/macos/build.sh" "$OUT"
"$OUT" --version
"$OUT" --self-check

if [ -n "$WRITE_CONFIG" ]; then
  python3 - "$OUT" "$WRITE_CONFIG" << 'PYEOF'
import json
import sys
from pathlib import Path

bin_path = str(Path(sys.argv[1]).expanduser().resolve())
cfg_path = Path(sys.argv[2]).expanduser()
cfg_path.parent.mkdir(parents=True, exist_ok=True)

data = {}
if cfg_path.is_file():
    raw = cfg_path.read_text(encoding="utf-8").strip()
    if raw:
        data = json.loads(raw)

servers = data.setdefault("mcpServers", {})
servers["cua"] = {
    "command": bin_path,
    "args": ["--mcp"],
}

cfg_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
print(f"Registered mcpServers.cua in {cfg_path}")
PYEOF
else
  ABS_OUT="$(python3 -c 'import sys; from pathlib import Path; print(Path(sys.argv[1]).expanduser().resolve())' "$OUT")"
  cat << EOF

Add this entry to your MCP client configuration:
{
  "mcpServers": {
    "cua": {
      "command": "$ABS_OUT",
      "args": ["--mcp"]
    }
  }
}
EOF
fi
