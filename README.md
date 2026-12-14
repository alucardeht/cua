# Desktop Computer Use (`cua`)

By [Julio Lena](https://quietmage.com) · [@JulioLena](https://x.com/JulioLena)

Local desktop Computer Use MCP server + cross-platform CLI + Agent Skill (zero-dependency native Swift on macOS; lightweight Python stdlib + `Pillow` on Windows and Linux) for operating desktop applications, simulators, and already-open browsers in the background with minimal focus and cursor disruption.

> **Status & Intent Notice (Read First)**
>
> This repository is a **working open-source reference implementation** of local desktop Computer Use—built to show clearly **what it does and how the OS pieces fit together** (background capture, collapsed-container accessibility pruning, single-dispatch non-interference input tiers, strict readback verification, and occlusion-clipped overlays) so you (or your agent) can either drop it in directly or adapt those mechanics inside your own stack.
>
> The macOS Swift engine is modularized under `macos/Sources/` with a single canonical `schema.json` shared with the Windows Python backend, and everything here is tested and usable right now. That said, **I do not guarantee ongoing active maintenance** for every future OS update—if future macOS or Windows releases introduce OS drift, expect to make localized adjustments or fork freely under the MIT license.

---

## Agent Installation & Configuration Playbook

This section is written directly for an AI coding agent or LLM installing and wiring `cua` into whatever host harness the user is running (Claude Code, Codex, Cursor, Windsurf, Gemini CLI, Antigravity, VS Code MCP, or any custom stdio MCP client).

### 1. Detect Platform and Choose Your Path

| Platform | Primary Surface | Requirements |
|---|---|---|
| **macOS** | Compiled native Swift stdio MCP server (`bin/cua --mcp`) + `window_cua.py` CLI | Xcode Command Line Tools (`swiftc`), Screen Recording & Accessibility permissions for the host app |
| **Windows** | Modular Python stdio MCP server (`windows/cua_windows_mcp.py --mcp`) + PowerShell UIA worker + `window_cua.py` CLI | Python 3.10+, `Pillow` (`python -m pip install --user Pillow`), standard interactive desktop session |
| **Linux** | CLI track (`skills/computer-use/scripts/window_cua.py`) | Python 3.10+, `Pillow`, X11 utilities (`wmctrl`, ImageMagick `import`, `xdotool`, `xprintidle`, `xclip`) or AT-SPI2 |

### 2. Build and Verify Locally

Clone or keep this repository at any stable path (referred to below as `<REPO_DIR>`). Do not commit compiled binaries (`bin/` is git-ignored).

**macOS:**

```bash
cd "<REPO_DIR>"
bash install.sh
# Optional custom binary destination:
# bash install.sh --out "$HOME/.local/bin/cua"
```

`install.sh` regenerates `macos/Sources/SchemaEmbedded.swift` from `schema.json`, compiles `macos/Sources/*.swift` into `<REPO_DIR>/bin/cua` with `swiftc -O -parse-as-library`, ad-hoc signs it, and runs `--version` and `--self-check`.

**Windows (PowerShell):**

```powershell
cd "<REPO_DIR>"
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

`install.ps1` verifies Python and Pillow, then runs `windows\cua_windows_mcp.py --version` and `--self-check`.

**Linux:**

```bash
cd "<REPO_DIR>"
python3 skills/computer-use/scripts/window_cua.py list-windows
```

### 3. Register the Stdio MCP Server in the User's Agent Host

Ask the user before editing any global harness configuration file. Register a single stdio MCP server named `cua` using the host's native MCP config mechanism:

**Generic MCP JSON (macOS):**

```json
{
  "mcpServers": {
    "cua": {
      "command": "/ABSOLUTE/PATH/TO/cua/bin/cua",
      "args": ["--mcp"]
    }
  }
}
```

**Generic MCP JSON (Windows):**

```json
{
  "mcpServers": {
    "cua": {
      "command": "python",
      "args": [
        "C:\\ABSOLUTE\\PATH\\TO\\cua\\windows\\cua_windows_mcp.py",
        "--mcp"
      ]
    }
  }
}
```

Notes for adapting to specific agent harnesses:

- **JSON-config MCP hosts** (Cursor, Windsurf, Claude Desktop, Gemini CLI, Antigravity, etc.): pass `--write-config /path/to/mcp_config.json` to `install.sh` or `-WriteConfig C:\path\to\mcp_config.json` to `install.ps1` to merge `mcpServers.cua` cleanly without overwriting other servers.
- **CLI-registered MCP hosts** (e.g. Claude Code `claude mcp add`, Codex `codex mcp add`, or TOML-based configs): translate `command` and `args` directly into that host's registration command or config schema.
- **Tool eagerness:** If the host supports per-tool eager loading, the 4 tools are `cua_windows`, `cua_observe`, `cua_act`, and `cua_close_stream`. Standard stdio MCP clients discover them automatically via `tools/list`.
- **Optional environment variables:**
  - `CUA_DISABLE_OVERLAY=1`: disables the floating non-activating virtual cursor overlay (useful in headless CI or automated tests).
  - `CUA_PACE=natural` (macOS): enables synchronous curved glide pacing between chained clicks; default `auto` runs non-blocking.
  - `CUA_WINDOW_SCRIPT=/path/to/window_cua.py` (Windows): overrides automatic sibling discovery of `skills/computer-use/scripts/window_cua.py`.

### 4. Wire the Agent Skill (Optional but Recommended)

`skills/computer-use/` follows the standard `SKILL.md` layout (plus `references/bootstrap.md`, `references/os-internals.md`, `scripts/window_cua.py`, `templates/`, `agents/openai.yaml`).

- If the user's agent supports skills, symlink or copy `skills/computer-use` into the host's skills directory (for example `~/.claude/skills/computer-use`, `~/.codex/skills/computer-use`, `~/.agents/skills/computer-use`, or the project's `.skills/` / `.cursor/` rules folder).
- If the host does not load `SKILL.md` directories natively, summarize the operating rules from `skills/computer-use/SKILL.md` into the user's system prompt or project instructions (observe first, batch actions with `wait_text`/`wait_gone`, rely on direct `type` instead of manual click + select-all + delete, keep `stop_on_error: true`, and call `cua_close_stream` when done).

### 5. Enable OS Permissions

- **macOS:** Grant **Screen Recording** and **Accessibility** in **System Settings > Privacy & Security** to the host application (the IDE, desktop agent, or terminal app spawning `bin/cua`). Verify both show `true` in `bin/cua --self-check`.
- **Windows:** Run inside the user's interactive desktop session (not a headless service) and keep target windows open (occluded behind other windows is fine, but do not taskbar-minimize GPU-accelerated windows). Install `ffmpeg` (e.g. `winget install --id Gyan.FFmpeg -e --scope user`) only if you need `.mp4` recording via `window_cua.py` (Windows Media Foundation is used as fallback).
- **Linux:** Ensure `DISPLAY` is set on X11 (or AT-SPI2 / `xdg-desktop-portal` on Wayland).

### 6. Verify the Installation

```bash
# macOS unit tests & capability self-check
./bin/cua --unit-test
./bin/cua --self-check

# Full cross-platform test suite (macOS, Windows, and CLI wrapper)
python3 -W error -m unittest discover -s tests -p "test_*.py" -v

# Opt-in isolated Chrome live regression suite on macOS (never touches your personal browser)
CUA_LIVE_BROWSER_TESTS=1 python3 -W error -m unittest tests/test_cua_macos_live_browser.py -v

# Opt-in isolated Chrome/Edge live regression suite on Windows PowerShell (never touches your personal browser)
# $env:CUA_LIVE_BROWSER_TESTS='1'; python -W error -m unittest tests/test_cua_windows_live_browser.py -v
```

Tests requiring a different OS desktop skip automatically when run on the opposite platform.

---

## Unified 4-Tool MCP Contract

Both `macos/Sources/*.swift` and `windows/cua_windows_mcp.py` derive their tool definitions from the single source of truth [`schema.json`](schema.json), identify as server `"cua"`, and expose the same 4 coarse-grained stdio tools (supporting both newline-delimited JSON-RPC and `Content-Length:` LSP-style framing):

| Tool | Required Args | Optional Args | Purpose |
|---|---|---|---|
| `cua_windows` | — | `open_app`, `open_url`, `new_window` (`false`), `agent_id` | Lists visible desktop windows (`wid`, `pid`, `app`, `title`, `rect`, `FOCUSED`, `owner`) or launches a validated app/`http(s)`/`about:blank` URL/dedicated same-profile browser window (auto-cascaded away from sibling leased windows, reporting `new_window_id`) without stealing focus |
| `cua_observe` | `window_id` | `image` (`true`), `ax` (`true`), `max_edge` (`1024` inline, `1280` with `save_path`), `save_path`, `crop` (`[x,y,w,h]`), `tabs` (`"compact"`\|`"all"`), `query`, `agent_id` | Returns cached accessibility elements (`e1..eN`, hoisted tabs, `sel`/`dis` flags, compact `@cx,cy` coords, offscreen match hints when `query` is set) and an inline base64 JPEG in unified `coord_space` in one turn without blocking other windows, with fail-fast symlink-safe atomic `save_path` |
| `cua_act` | `window_id`, `actions` | `observe_after` (`true`), `ax_mode` (`"auto"`\|`"diff"`\|`"full"`), `image` (`"auto"`\|`"always"`\|`"never"`), `allow_activate` (`true`), `stop_on_error` (`true`), `settle_ms`, `max_edge` (`1024`), `collage_path`, `agent_id` | Executes batched background-first actions, automatically waits up to `wait_for_ms` (default `1500ms`) for missing targets after a prior mutating step, supports `optional: true` (`optional_not_found`/`optional_timeout`), serializes same-PID mutations and global Tier 4 HID/file dialogs across concurrent agents via strict-hierarchy locks + shared focus epochs, enforces cooperative `agent_id` window leases (`window_owned_by_other_agent`), waits for physical keyboard idle and detects mid-typing user keystrokes, enforces strict NBSP-aware readback verification (withholding `Return` on mismatched `submit: true`), guards against manual tab switches (`user_switched_tab`) and concurrent human input (`yielded_user_active`), animates an occlusion-clipped virtual cursor + step status pill + `annotate` callouts, and returns compact stable-ID AX diffs + deduplicated conditional JPEG (`image=unchanged` when unchanged under `image="auto"`) |
| `cua_close_stream` | — | `window_id`, `agent_id`, `force` (`false`) | Closes active capture streams, clears cached element handles, hides the virtual cursor overlay, and releases window leases for `window_id`, `agent_id`, or unprotected windows (`force: true` tears down all) |

### Supported `cua_act` Actions

- **Click / Hover / AX Action:** `{"click": "e4"}`, `{"type": "click", "id": "e4"}`, `{"type": "click", "query": "Save", "role": "button", "modifiers": ["cmd"]}`, `{"type": "click", "x": 320, "y": 180, "button": "right", "double": true}`, `{"type": "hover", "id": "e4"}`, or `{"type": "ax_action", "id": "e4", "action": "AXScrollToVisible"}`
- **Type / Set Value:** `{"type": "type", "id": "e2", "value": "Hello", "submit": true}` (waits for physical keyboard idle, focuses, clears by default, detects mid-typing interference, verifies strict readback with `diff_at=` diagnostics and redacts secrets, and withholds `Return` on `submit: true` if readback mismatches; pass `"clear": false`, `"append": true`, or `"shift_enter_newlines": true` for chats where Enter sends)
- **Dropdown Select:** `{"type": "select", "id": "e5", "option": "Programming"}` (supports custom ARIA comboboxes, SPA portals, and native HTML `<select>` including empty initial `<option value="">`)
- **File Picker Select:** `{"type": "select_file", "path": "/abs/path/file.png", "id": "e6"}` (optional trigger `id`/`query`/`x`,`y`; verifies dialog open/close and preserves clipboard on macOS)
- **Keyboard Shortcut / Held Key:** `{"type": "key", "value": "cmd+l"}` (macOS) / `{"type": "key", "value": "ctrl+l"}` (Windows), with optional `"hold_ms": 300` for held game/tool keys
- **Scroll, Scroll-To, Drag & Continuous Stroke:** `{"type": "scroll", "x": 400, "y": 300, "delta": -5, "dx": 0}`, `{"type": "scroll_to", "query": "Save"}` (handles Chromium 1px edge-clamped offscreen AX rects on macOS), `{"type": "drag", "from_x": 100, "from_y": 200, "to_x": 300, "to_y": 200}` (also supports `from_id`/`from_query`/`to_id`/`to_query` across macOS and Windows), or `{"type": "stroke", "points": [[100, 100], [180, 140], [220, 220]], "curve": "linear", "closed": false}` (continuous multi-point path without lifting the mouse button; also supported via `drag.points`, with Raw Input / delta movement for 3D viewports and auto-image feedback on canvas apps)
- **Wait, Annotate & Capture:** `{"type": "wait_text", "query": "Confirm", "ms": 2500}`, `{"type": "wait_gone", "query": "Confirm", "ms": 2500}`, `{"type": "wait_change", "ms": 2500}`, `{"type": "wait_ms", "ms": 250}`, `{"type": "annotate", "query": "Publish", "label": "Ready for review", "ms": 2500}` (non-mutating overlay highlight + callout excluded from capture), `{"type": "capture", "crop": [100, 100, 640, 360], "label": "Step 1"}` (combine with `collage_path` to stitch frames into one `<= 1536px` grid image). Add `"optional": true` on any targeted step or `wait_*` to continue cleanly on `optional_not_found`/`optional_timeout`, or `"wait_for_ms": 3000` (`0..10000`; defaults to `1500ms` after a prior mutating step when not optional).

### Key Reliability & Security Design Notes

- **Low-latency, low-token loop:** Event-driven `SCStream` frame-generation wakeups (`NSCondition`) and adaptive AX-polled `select_file` replace blind polling sleeps on macOS; adaptive post-mutation `wait_for_ms` + `optional: true` eliminate unnecessary `wait_ms` steps and abort storms; inline captures default to `1024px` (`1280px` with `save_path`) and skip re-sending unchanged frames (`image=unchanged`) under `image="auto"`.
- **Single-dispatch web input (no double-clicks on macOS 27+):** Regular web controls dispatch once through SkyLight background input without speculative post-click replay clicks that toggle delayed dropdowns open and shut; Tier 4 / micro-hop escalation stays strictly excluded from browser/web windows while remaining active for non-browser canvas/game apps.
- **Strict readback & user-keyboard non-interference:** Both backends wait for physical keyboard idle before keyboard-mutating steps, detect user typing mid-input, reject mid-string typos (no fuzzy middle-ignoring pass), normalize rich-text NBSPs, redact password/secret readbacks, and refuse to press `Return` on `submit: true` if readback mismatches.
- **Hardened host boundaries:** Strict URL/app allowlists (`http://`, `https://`, `about:blank`, no leading `-` flags), full ancestor-chain symlink rejection + atomic writes on `.png`/`.jpg`/`.jpeg` outputs, lock-safe coordination state writes, `CFGetTypeID`-checked macOS AX/CG casts with zero `as!` force-casts, and `_cli_inspect` gated strictly behind `--cli-bridge`.

### When to Use the CLI (`skills/computer-use/scripts/window_cua.py`)

Use the MCP server for interactive observe/act loops. On macOS, `window_cua.py` delegates background `inspect-window`, `batch-act`, and `select-file` actions to the compiled `bin/cua` binary via `_macos_native_client.py` (`--mcp --cli-bridge`), supporting `--agent-id` / `CUA_AGENT_ID` lease sharing and full conflict reporting. Use `window_cua.py` for H.264 `.mp4` recording (`batch-act --record-mp4`), gridded visual scout sheets or contact sheets, native OS file dialogs (`select-file --query`), file-explorer reveal (`open-path --select`), `.tmp/validation/` cleanup (`clean-validation`), Linux desktops, or environments without MCP support.

---

## Architecture & Repository Layout

```text
.
├── schema.json                         # Canonical 4-tool MCP JSON schema shared by macOS Swift and Windows Python
├── install.sh                          # macOS Swift compiler + self-check + optional MCP config merger
├── install.ps1                         # Windows Python/Pillow verifier + self-check + optional MCP config merger
├── macos/
│   ├── build.sh                        # Regenerates SchemaEmbedded.swift from schema.json and builds ./bin/cua with swiftc -O
│   └── Sources/                        # Modular zero-dependency Swift 6 engine (SkyLightBridge, CaptureManager, AXHelpers,
│                                       #   AXCache, AXWalker, ConcurrencyCoordinator, VirtualCursorOverlay, InputPrimitives,
│                                       #   ActionDispatcher, MCPServer, SchemaEmbedded, Main)
├── windows/
│   ├── cua_windows_mcp.py              # Python stdio MCP server loading schema.json and validating the window_cua.py Win32 contract
│   ├── uia_worker.ps1                  # Persistent DPI-aware PowerShell UIA worker (with SPA #root portal rescue)
│   └── win_*.py                        # Modular coord, capture, cache, UIA, input, SendInput, batch, and overlay engines
├── skills/computer-use/
│   ├── SKILL.md                        # Portable Agent Skill instructions
│   ├── scripts/
│   │   ├── window_cua.py               # Cross-platform CLI (macOS, Windows, Linux) + validated Windows engine
│   │   └── _macos_native_client.py     # Persistent stdio bridge from window_cua.py to bin/cua (--mcp --cli-bridge)
│   ├── references/                     # bootstrap.md & os-internals.md
│   └── templates/                      # Sample scout/record JSON action files
└── tests/
    ├── test_cua_macos.py               # Compiled unit tests, schema parity, security gates, and live macOS MCP integration tests
    ├── test_cua_macos_live_browser.py  # Opt-in isolated Chrome live regression suite on macOS (CUA_LIVE_BROWSER_TESTS=1)
    ├── test_cua_windows.py             # Windows unit + live desktop MCP integration tests
    ├── test_cua_windows_live_browser.py # Opt-in isolated Chrome/Edge live regression suite on Windows (CUA_LIVE_BROWSER_TESTS=1)
    └── test_window_cua.py              # Cross-platform CLI unit tests
```

---

## Future Maintenance & Patch Guide (For Agents Updating This Later)

Everything runs locally with **zero external APIs** (zero dependencies for the native macOS Swift binary; Python's standard library + `Pillow` plus native OS frameworks on Windows and Linux).

- **Windows (`windows/` + `window_cua.py`):** Uses exclusively public, documented Win32, DWM, GDI, and .NET UI Automation APIs (`PrintWindow`, `SendInput`, `PostMessageW`, `AttachThreadInput`, `DwmGetWindowAttribute`, `SetWindowDisplayAffinity`, `UIAutomationClient`). Unlikely to break across Windows updates; note that modern Chromium/Gecko renderers on Windows may ignore unfocused `WM_CHAR`/`WM_KEYDOWN` when not using UIA `ValuePattern`, in which case `allow_activate: true` or a future opt-in CDP/WebDriver BiDi bridge can be added.
- **macOS (`macos/Sources/`):** Uses public frameworks (`ScreenCaptureKit`, `ApplicationServices` `AXUIElement`, `CoreGraphics`, `AppKit`, `QuartzCore`) **plus** an optional runtime-loaded bridge (`macos/Sources/SkyLightBridge.swift`) into Apple's private `/System/Library/PrivateFrameworks/SkyLight.framework` and `_AXUIElementGetWindow` so Tier 3 can deliver background clicks and keystrokes to occluded windows without stealing focus.
  - Because every private symbol is resolved dynamically via `dlopen`/`dlsym`, if a future macOS version renames or restricts a symbol, the binary still compiles and falls back to public APIs (`ScreenCaptureKit`, `AXUIElement`, `CGEvent.postToPid`, `/usr/sbin/screencapture`, Tier 4 HID-idle-gated assist).
  - If background focus or keyboard delivery stops working on a future macOS release, inspect `macos/Sources/SkyLightBridge.swift`: specifically `focusRecord`/`makeKeyWindowRecord` (`SLPSPostEventRecordTo`), `SLEventPostToPid`, `isWindowLocationLocal` (`CGEventSetWindowLocation` coordinate convention for macOS 27+), and private `CGEvent` integer fields `40`, `51`, `58`, `91`, `92`. Unsafe raw `CGEvent` memory-offset probing (`SLSEventAuthenticationMessage`) was removed after confirming `SLEventPostToPid` delivers background web input cleanly on macOS 27+ without it.

---

## Author

Built by **Julio Lena**. I also build indie games, apps, and write technical books on solo software and game development at [quietmage.com](https://quietmage.com).

Updates and technical notes on [X (@JulioLena)](https://x.com/JulioLena) and [LinkedIn](https://www.linkedin.com/in/julio-lena-dev/).

---

## License

MIT — see [LICENSE](LICENSE).
