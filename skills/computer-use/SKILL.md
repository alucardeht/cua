---
name: computer-use
description: Operate desktop applications, windows, and browsers on the user's machine with minimal interference, high throughput, and low token overhead. Use when a task requires inspecting or controlling graphical applications, native software, games, simulators, or live browser windows across Windows, macOS, or Linux. Do not use for tasks solvable purely through workspace file edits or standard CLI commands.
---

# Computer Use

Operate desktop apps and already-open browser windows via the local `cua` stdio MCP server (macOS/Windows) or [scripts/window_cua.py](scripts/window_cua.py) (Linux, video recording, contact sheets, file dialogs, and non-MCP hosts), keeping user focus, physical cursor, and active tabs undisturbed whenever the OS permits.

Read [references/bootstrap.md](references/bootstrap.md) only if no window-automation surface or OS permission is active. Read [references/os-internals.md](references/os-internals.md) only when diagnosing Win32/CoreGraphics/X11 quirks or modifying `window_cua.py`.

## Operator Invariants

- **Unified `cua` MCP fast path (when mounted):** Call `cua_windows` -> `cua_observe` (returns cached `e1..eN` handles + inline JPEG capped at `1024px` by default or `1280px` with `save_path` in unified `coord_space`, plus optional `crop`) -> `cua_act` (batched `click`/`hover`/`select`/`select_file`/`type` (optional `shift_enter_newlines: true` for chats)/`key` (optional `hold_ms`)/`scroll`/`scroll_to`/`drag`/continuous multi-point `stroke` or `path` (`points: [[x,y], ...]`, optional `closed: true`)/`wait_text`/`wait_gone`/`wait_change`/`wait_ms`/`annotate`/`capture`, plus optional `optional: true`, `wait_for_ms`, `modifiers`, `foreground`, and `collage_path` to stitch `capture` steps into a `<= 1536px` grid in one turn) -> `cua_close_stream` at completion. If a mounted `cua` MCP call fails with a transient connection-closed error (e.g. after a server reload), use `window_cua.py` only for the immediate step and probe `cua_windows` once on the next user turn instead of staying stuck on CLI for the rest of the conversation. Avoid parallel `screencapture`/`osascript`/ad-hoc GUI scripts when `cua_observe` or `cua_act` covers it natively.
- **Hard prohibitions:** Never read application UI source code to guess click coordinates, write ad-hoc GUI automation scripts, use raw `explorer.exe`/`Start-Process`, use AppleScript `execute ... javascript`, minimize GPU-accelerated windows needed for capture, or inspect raw `.mp4` binaries directly as text/images.
- **Non-interference hierarchy:** Verified accessibility actions (Tier 1: `AXPress`/`AXSelected`/`AXScrollToVisible` or UIA `Invoke`/`SelectionItem`/`Toggle`/`Value`) -> non-web AX hit-test (Tier 2) -> occluded-safe background window messaging (Tier 3: SkyLight `SLPSPostEventRecordTo` + `SLEventPostToPid` on macOS, or Win32 child-`HWND` `PostMessageW` on Windows) -> HID-idle-gated foreground assist (Tier 4) ONLY for visual canvases/games ignoring background input or explicit `--record-mp4` foreground bursts.

## Fast, Error-Free Browser & Desktop Driving

- **Pick the target window once:** Run `cua_windows` to identify `wid` by `app`, `title`, and `FOCUSED`, then run `cua_observe` (pass `image: false` for instant text-only accessibility refresh; `tabs: "compact"` shows the active tab + count when >6 tabs while keeping all tabs searchable via `query`+`role:"tab"`, pass `tabs: "all"` to list every tab, and pass `query` to filter and detect off-viewport matches).
- **Use a dedicated window for long multi-step or multi-agent browser flows:** When the user is actively browsing in the same browser—or when 2–3 agents share the same logged-in browser simultaneously—spawn one dedicated window per agent via `cua_windows(open_app="...", open_url="...", new_window=true, agent_id="<unique-id>")`, pass that same `agent_id` on `cua_observe`/`cua_act` (and matching `--agent-id` or `CUA_AGENT_ID` on any `window_cua.py` CLI call), never escalate to `--mode foreground-burst` to bypass a lease conflict, and release ONLY your own window via `cua_close_stream(window_id=...)` or `cua_close_stream(agent_id="<unique-id>")`. Never act on a window tagged with another agent's `owner=` lease.
- **Switch tabs & scroll cleanly:** Use the hoisted `tab` entries (`e1..eK`) from `cua_observe` (`{"type":"click","id":"e2"}` or `{"type":"click","query":"Exact Tab Title","role":"tab"}`; active tabs return `already_selected`). Reach off-viewport sections directly with `{"type":"scroll_to","query":"..."}` instead of blind scroll loops; `scroll` verifies displacement automatically.
- **Fill fields directly with `type`:** Use `{"type":"type","id":"e41","value":"..."}` (or `query`/`role`). `type` focuses the element, waits for physical keyboard idle, refreshes live coordinates, clears existing text by default (`clear: true`; pass `append: true` or `clear: false` to preserve text), detects mid-typing user keystroke interference, enforces strict readback verification with exact mismatch offsets (`diff_at=`), and withholds `Return` on `submit: true` if readback stays mismatched—never prepend manual `click` + `cmd+a`/`ctrl+a` + `Delete` before `type`. Before final submission on high-stakes forms (publishing, billing, checkout, rich-text editors, or any fallback paste/foreground step), re-verify filled field values in `cua_observe`/`inspect-window` readback (or screenshot for rich-text/iframe fields whose AX value is omitted) so stray user keystrokes never ship silently.
- **Chain multi-step forms and modals in one call:** Combine `select` (`{"type":"select","id":"e5","option":"..."}`, or `x, y` when a custom/blank DOM dropdown is omitted from AX), `select_file` (`{"type":"select_file","path":"/abs/path/file.png","id":"e6"}` for native OS file pickers without fighting foreground dialogs or clobbering the clipboard), optional dismissals (`"optional": true` — continues cleanly on `optional_not_found`/`optional_timeout`), and `wait_text`/`wait_gone`/`wait_change` instead of blind `wait_ms` sleeps, ad-hoc `python3 -c` scripts calling `window_cua.py`, or one-click-per-turn loops. After any mutating step, targeted selectors automatically poll accessibility up to `wait_for_ms` (default `1500ms`, `0ms` when `optional: true`; override `0..10000ms`), so chain `click -> type/click` across fast modals without padding `wait_ms`. Prefer `image: "auto"` (omits unchanged inline frames as `image=unchanged`) instead of spamming `image: "always"`; use `{"type":"annotate","query"/"id"/"x,y","label":"...","ms":2500}` to visually highlight UI targets for the user without clicking or stealing focus. Rely on `ax_mode: "auto"` compact diffs and `closest=[...]` hints on `target_not_found`. Never mix `cua_observe` `coord_space` coordinates into `window_cua.py` CLI calls.
- **Respect safety stops:** Keep `stop_on_error: true` (default) so `target_not_found`, manual tab switches (`user_switched_tab`), concurrent human input (`yielded_user_active`), or failed verification halts remaining steps cleanly instead of sending blind input.
- **Crash / repeated-loss circuit breaker:** If a browser tab crashes (`renderer_crashed_or_blank=true` or `ax_count=0` on a previously populated web page), or the same save/navigation transition loses form state **twice in a row**, stop immediately instead of rebuilding the form a 3rd time—report exact verified progress and suggest switching browsers or changing the save flow.

## CLI Execution Tracks (`scripts/window_cua.py`)

Use the CLI for Linux, H.264 `.mp4` recording, scout/contact sheets, OS file dialogs (`select-file`), file-explorer reveal (`open-path`), validation cleanup (`clean-validation`), or non-MCP hosts. Keep every shell call compact and avoid 1-click-per-turn ping-pong:

1. **Track A — Text-First (`element_count > 0`, accessible apps & web):**
   - Scout once via `inspect-window --mode ax` (compact JSON, zero screenshots).
   - Drive whole forms/modals in one turn via `batch-act --inspect-after` using live `"query"`/`"role"` selectors, `"wait_ready"`, and `"AXScrollToVisible"`.
2. **Track B — Visual Grid (`element_count == 0`, games & custom canvas):**
   - **Pass 1 (`inspect-window`):** `--sweep-dir .tmp/validation --actions-file .tmp/validation/scout.json --output .tmp/validation/scout-sheet.png` (renders Set-of-Mark badges + coordinate grid when `element_count == 0`).
   - **Pass 2 (`batch-act`):** `--sweep-dir .tmp/validation --actions-file .tmp/validation/record.json --contact-sheet .tmp/validation/contact-sheet.png` (add `--record-mp4 .tmp/validation/demo.mp4 --mode foreground-burst --fps 30` only when motion capture is required).

### CLI Action Vocabulary (`batch-act`)

- Selectors on targeted actions: `"query"`, optional `"role"` (`"button"`, `"input"`, `"link"`, `"checkbox"`, `"combobox"`, `"AXButton"`), `"exact"`, `"nth"`, integer `"element"`, or string `element_token`.
- Actions: `click` (`element`/`query` or `x, y`, `button`, `double`, `hold_ms`, `required`), `set_value` (`element`/`query`, `value`, `submit`), `paste` (`value`, optional `element`/`query`), `text` (`value`), `key` (`Return`, `Escape`, `Tab`, `"ctrl+a"`, `"cmd+shift+g"`, `code`), `scroll` (`element`/`query` or `x, y`, `delta`), `move`, `drag` (`from_*`/`to_*`), `ax_action` (`element`/`query`, `"AXPress"`/`"AXShowMenu"`/`"AXScrollToVisible"`/`"AXFocus"`/`"AXConfirm"`/`"AXCancel"`/`"performSecondaryAction"`), `select_file` (`path`, optional `element`/`query`), `wait_ready` (`ms`, optional `query`, `role`), `wait_change` (`ms`), `wait_ms` (`ms`).

```bash
python3 "$SKILL_DIR/scripts/window_cua.py" list-windows

# Track A: fast zero-image AX scout -> macro batch + post-batch AX state (pass --agent-id or CUA_AGENT_ID on leased windows)
python3 "$SKILL_DIR/scripts/window_cua.py" inspect-window --window-id <id> --mode ax --wait-ready-ms 1000 --agent-id <id>
python3 "$SKILL_DIR/scripts/window_cua.py" batch-act \
  --window-id <id> --agent-id <id> --actions-file .tmp/validation/form.json --stop-on-unchanged --inspect-after --wait-ready-ms 1200

# Helpers & cleanup
python3 "$SKILL_DIR/scripts/window_cua.py" open-path --path .tmp/validation/contact-sheet.png --select
python3 "$SKILL_DIR/scripts/window_cua.py" open-browser-window --app "msedge" --isolated --url "https://example.com"
python3 "$SKILL_DIR/scripts/window_cua.py" select-file --window-id <id> --query "Upload" --role button --agent-id <id> --path /abs/path/file.pdf
python3 "$SKILL_DIR/scripts/window_cua.py" clean-validation --dir .tmp/validation
```

Keep `.tmp/validation/` clean via `--sweep-dir` before capture rounds, close temporary windows you opened, and run `clean-validation` when finished.
