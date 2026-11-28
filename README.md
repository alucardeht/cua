# Desktop Computer Use (`cua`)

By [Julio Lena](https://quietmage.com) · [@JulioLena](https://x.com/JulioLena)

Local desktop Computer Use MCP server + cross-platform CLI + Agent Skill (zero-dependency native Swift on macOS; lightweight Python stdlib + `Pillow` on Windows and Linux) for operating desktop applications, simulators, and already-open browsers in the background with minimal focus and cursor disruption.

> **Status, Intent & Architecture Notice (Read First)**
>
> This repository is a **reference idea and working proof-of-concept**—not a polished production codebase, and not something I put heavy architectural effort into. The code structure is intentionally rough in places (for example, the macOS engine lives in a single multi-thousand-line Swift file rather than a cleanly factored module hierarchy) because the goal was simply to prove out the OS mechanics quickly, not to showcase software architecture.
>
> The real intent is for you (or your agent) to understand **what it does and how the OS pieces fit together**—background capture, collapsed-container accessibility pruning, non-interference input tiers, and occlusion-clipped overlays—and re-implement those ideas cleanly inside your own stack. That said, everything here is tested and usable right now if you just want to drop it in and run it as-is.
>
> **I do not actively maintain this repository**, and it does **not** mirror everything I keep or continue evolving privately. If future macOS or Windows updates cause OS drift, expect to make localized adjustments or build your own cleaner implementation from these concepts. Fork freely under the MIT license.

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

`install.sh` compiles `<REPO_DIR>/bin/cua` with `swiftc -O -parse-as-library`, ad-hoc signs it, and runs `--version` and `--self-check`.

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
```

Tests requiring a different OS desktop skip automatically when run on the opposite platform.

---

## Unified 4-Tool MCP Contract

Both `macos/cua_macos.swift` and `windows/cua_windows_mcp.py` identify as server `"cua"` and expose the same 4 coarse-grained stdio tools (supporting both newline-delimited JSON-RPC and `Content-Length:` LSP-style framing):

| Tool | Required Args | Optional Args | Purpose |
|---|---|---|---|
| `cua_windows` | — | `open_app`, `open_url`, `new_window` (`false`), `agent_id` | Lists visible desktop windows (`wid`, `pid`, `app`, `title`, `rect`, `FOCUSED`, `owner`) or launches an app/URL/dedicated same-profile browser window (auto-cascaded away from sibling leased windows, reporting `new_window_id`) without stealing focus |
| `cua_observe` | `window_id` | `image` (`true`), `ax` (`true`), `max_edge` (`1280`), `save_path`, `crop` (`[x,y,w,h]`), `agent_id` | Returns cached accessibility elements (`e1..eN`, hoisted tabs, `sel`/`dis` flags, compact `@cx,cy` coords) and an inline base64 JPEG in unified `coord_space` in one turn without blocking other windows |
| `cua_act` | `window_id`, `actions` | `observe_after` (`true`), `ax_mode` (`"auto"`\|`"diff"`\|`"full"`), `image` (`"auto"`\|`"always"`\|`"never"`), `allow_activate` (`true`), `stop_on_error` (`true`), `settle_ms`, `max_edge`, `collage_path`, `agent_id` | Executes batched background-first actions, serializes same-PID mutations and global Tier 4 HID/file dialogs across concurrent agents via strict-hierarchy locks + shared focus epochs, enforces cooperative `agent_id` window leases (`window_owned_by_other_agent`), guards against manual tab switches (`user_switched_tab`) and concurrent human input (`yielded_user_active`), animates an occlusion-clipped virtual cursor, and returns compact stable-ID AX diffs + conditional JPEG |
| `cua_close_stream` | — | `window_id`, `agent_id`, `force` (`false`) | Closes active capture streams, clears cached element handles, hides the virtual cursor overlay, and releases window leases for `window_id`, `agent_id`, or unprotected windows (`force: true` tears down all) |

### Supported `cua_act` Actions

- **Click / Hover / AX Action:** `{"click": "e4"}`, `{"type": "click", "id": "e4"}`, `{"type": "click", "query": "Save", "role": "button", "modifiers": ["cmd"]}`, `{"type": "click", "x": 320, "y": 180, "button": "right", "double": true}`, `{"type": "hover", "id": "e4"}`, `{"type": "ax_action", "id": "e4", "action": "AXScrollToVisible"}`
- **Type / Set Value:** `{"type": "type", "id": "e2", "value": "Hello", "submit": true}` (focuses, clears by default, verifies full readback; pass `"clear": false`, `"append": true`, or `"shift_enter_newlines": true` for chats where Enter sends)
- **Dropdown Select:** `{"type": "select", "id": "e5", "option": "Programming"}`
- **File Picker Select:** `{"type": "select_file", "path": "/abs/path/file.png", "id": "e6"}` (optional trigger `id`/`query`/`x`,`y`; verifies dialog open/close and preserves clipboard on macOS)
- **Keyboard Shortcut / Held Key:** `{"type": "key", "value": "cmd+l"}` (macOS) / `{"type": "key", "value": "ctrl+l"}` (Windows), with optional `"hold_ms": 300` for held game/tool keys
- **Scroll, Drag & Continuous Stroke:** `{"type": "scroll", "x": 400, "y": 300, "delta": -5, "dx": 0}`, `{"type": "drag", "from_x": 100, "from_y": 200, "to_x": 300, "to_y": 200}` (also supports `from_id`/`from_query`/`to_id`/`to_query` across macOS and Windows), or `{"type": "stroke", "points": [[100, 100], [180, 140], [220, 220]], "closed": false}` (continuous multi-point path without lifting the mouse button; also supported via `drag.points`, with Raw Input / delta movement for 3D viewports and auto-image feedback on canvas apps)
- **Wait & Capture:** `{"type": "wait_text", "query": "Confirm", "ms": 2500}`, `{"type": "wait_gone", "query": "Confirm", "ms": 2500}`, `{"type": "wait_change", "ms": 2500}`, `{"type": "wait_ms", "ms": 250}`, `{"type": "capture", "crop": [100, 100, 640, 360], "label": "Step 1"}` (combine with `collage_path` to stitch frames into one `<= 1536px` grid image)

### When to Use the CLI (`skills/computer-use/scripts/window_cua.py`)

Use the MCP server for interactive observe/act loops. Use `window_cua.py` for H.264 `.mp4` recording (`batch-act --record-mp4`), gridded visual scout sheets or contact sheets, native OS file dialogs (`select-file`), file-explorer reveal (`open-path --select`), `.tmp/validation/` cleanup (`clean-validation`), Linux desktops, or environments without MCP support.

---

## Architecture & Repository Layout

```text
.
├── install.sh                          # macOS Swift compiler + self-check + optional MCP config merger
├── install.ps1                         # Windows Python/Pillow verifier + self-check + optional MCP config merger
├── macos/
│   ├── build.sh                        # Builds ./bin/cua (or $1) with swiftc -O and ad-hoc codesign
│   └── cua_macos.swift                 # Zero-dependency Swift native engine + stdio MCP server
├── windows/
│   ├── cua_windows_mcp.py              # Python stdio MCP server reusing window_cua.py
│   ├── uia_worker.ps1                  # Persistent DPI-aware PowerShell UI Automation worker
│   └── win_*.py                        # Modular coord, capture, cache, UIA, input, SendInput, batch, and overlay engines
├── skills/computer-use/
│   ├── SKILL.md                        # Portable Agent Skill instructions
│   ├── scripts/window_cua.py           # Cross-platform CLI (macOS, Windows, Linux) + shared Windows engine
│   ├── references/                     # bootstrap.md & os-internals.md
│   └── templates/                      # Sample scout/record JSON action files
└── tests/
    ├── test_cua_macos.py               # Compiled unit tests + live macOS MCP integration tests
    ├── test_cua_windows.py             # Windows unit + live desktop MCP integration tests
    └── test_window_cua.py              # Cross-platform CLI unit tests
```

---

## Future Maintenance & Patch Guide (For Agents Updating This Later)

Everything runs locally with **zero external APIs** (zero dependencies for the native macOS Swift binary; Python's standard library + `Pillow` plus native OS frameworks on Windows and Linux).

- **Windows (`windows/` + `window_cua.py`):** Uses exclusively public, documented Win32, DWM, GDI, and .NET UI Automation APIs (`PrintWindow`, `SendInput`, `PostMessageW`, `AttachThreadInput`, `DwmGetWindowAttribute`, `SetWindowDisplayAffinity`, `UIAutomationClient`). Unlikely to break across Windows updates; note that modern Chromium/Gecko renderers on Windows may ignore unfocused `WM_CHAR`/`WM_KEYDOWN` when not using UIA `ValuePattern`, in which case `allow_activate: true` or a future opt-in CDP/WebDriver BiDi bridge can be added.
- **macOS (`macos/cua_macos.swift`):** Uses public frameworks (`ScreenCaptureKit`, `ApplicationServices` `AXUIElement`, `CoreGraphics`, `AppKit`, `QuartzCore`) **plus** an optional runtime-loaded bridge (`SkyLightBridge` at the top of `macos/cua_macos.swift`) into Apple's private `/System/Library/PrivateFrameworks/SkyLight.framework` and `_AXUIElementGetWindow` so Tier 3 can deliver background clicks and keystrokes to occluded windows without stealing focus.
  - Because every private symbol is resolved dynamically via `dlopen`/`dlsym`, if a future macOS version renames or restricts a symbol, the binary still compiles and falls back to public APIs (`ScreenCaptureKit`, `AXUIElement`, `CGEvent.postToPid`, `/usr/sbin/screencapture`, Tier 4 HID-idle-gated assist).
  - If background focus or keyboard delivery stops working on a future macOS release, inspect `SkyLightBridge` (lines 1–330 of `macos/cua_macos.swift`): specifically `focusRecord`/`makeKeyWindowRecord` (`SLPSPostEventRecordTo`), `SLSEventAuthenticationMessage` + `extractEventRecord` `CGEvent` struct offsets, `isWindowLocationLocal` (`CGEventSetWindowLocation` coordinate convention), and private `CGEvent` integer fields `40`, `51`, `58`, `91`, `92`.

---

## Author

Built by **Julio Lena**. I also build indie games, apps, and write technical books on solo software and game development at [quietmage.com](https://quietmage.com).

Updates and technical notes on [X (@JulioLena)](https://x.com/JulioLena) and [LinkedIn](https://www.linkedin.com/in/julio-lena-dev/).

---

## License

MIT — see [LICENSE](LICENSE).
