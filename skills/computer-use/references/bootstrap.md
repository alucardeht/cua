# Computer Use Bootstrap and Capability Discovery

Read this reference only when a task requires computer use and no working surface or OS permission is currently active. Keep discovery minimal and portable.

## 1. Check already-available surfaces first

Before asking the user to install or configure anything, inspect what the current environment already exposes:

1. **Harness-native background computer-use surface:** Check whether the active harness exposes a built-in background window/accessibility driver (or an installed local `cua-driver` binary at `~/.local/bin/cua-driver`, `/Applications/CuaDriver.app/Contents/MacOS/cua-driver`, `~/.hermes/tools/cua-driver-*/cua-driver`, or `%LOCALAPPDATA%\cua-driver\cua-driver.exe`) that `scripts/window_cua.py` automatically detects and bridges to.
2. **Local OS precision helper (`scripts/window_cua.py`):** If shell execution and Python with Pillow are available on the host (outside a display-isolated sandbox), test `python3 "$SKILL_DIR/scripts/window_cua.py" list-windows`. Even when `cua-driver` is not installed, `window_cua.py` provides native OS fallback chains across macOS (`CoreGraphics` + `ApplicationServices` `AXUIElement` with `AXManualAccessibility` + `CGEventPostToPid`), Windows (`EnumWindows` + `PrintWindow` + `.NET` `UIAutomationClient` + child-`HWND` `PostMessageW`/`SendMessageW` with Per-Monitor DPI V2), and Linux (`wmctrl` + `import` + `xdotool`).
3. **Sandbox boundary check:** If `list-windows` returns `"sandbox_isolated": true`, zero windows, or permission errors inside a restricted terminal sandbox, do not conclude that the OS lacks windows; run the window command through the harness's non-sandboxed/host execution path or use the harness's native computer-use surface.

## 2. Subagent and model routing across harnesses

When the active harness supports delegating work to subagents with command or tool access, route the computer-use loop to the harness's fast multimodal tier so intermediate captures and element trees stay out of the main context window:

- Use the harness's built-in fast multimodal subagent tier (for example, a Flash/Lite multimodal tier, a configured lightweight subagent model, or an auxiliary vision/execution worker) with low or medium reasoning effort.
- Pass the subagent the exact target application/window goal, the non-interference contract, and the expected completion condition; have it run `inspect-window` (which combines Set-of-Mark numbered badges, web-prioritized element extraction, and incremental diffs), `select-file` (for deterministic file attachment by path), and `batch-act` (element-indexed or coordinate-targeted batches with virtual cursor feedback), returning only the final outcome and verification capture.
- Never instruct a subagent or main thread to run AppleScript `execute ... javascript` against Vivaldi, Chrome, Brave, Edge, Arc, or Safari; always inspect and act through `window_cua.py`.
- When the active harness does not expose shell or GUI tools to subagents, run the exact same `inspect-window` + `batch-act` sequence directly in the main thread.

## 3. Enable OS permissions and harness controls by platform

When the capability is blocked by a missing OS permission or harness toggle, ask the user for the exact minimal step required on their platform:

- **macOS:**
  - Grant **Screen Recording** (to capture background window buffers via `screencapture -l <window_id>` or `ScreenCaptureKit`) and **Accessibility** (to inspect `AXUIElement` / `AXWebArea` controls and dispatch background UI actions) to the active agent host or terminal application in **System Settings > Privacy & Security**.
  - `window_cua.py` automatically sets `AXManualAccessibility = true` and `AXEnhancedUserInterface = true` on target applications so Chromium browsers (Vivaldi, Chrome, Brave, Edge, Arc) and Electron apps expose their web DOM tree without enabling AppleScript JavaScript.
- **Windows:**
  - Ensure the process runs in the user's interactive desktop session (`Default` desktop in `Session > 0`) and that the target application is open (behind the active window is fine, but not minimized to the taskbar if hardware-accelerated).
  - Windows UI Automation (`UIAutomationClient`), Win32 `PrintWindow` (cropped to `DWMWA_EXTENDED_FRAME_BOUNDS`), and PID/owner-scoped `#32770` file dialog automation work out of the box in standard Windows user sessions without administrator elevation, unless the target window itself runs elevated (in which case the agent host must match its integrity level due to UIPI).
  - For fast real-time streaming H.264 `.mp4` encoding, install official `FFmpeg` via WinGet (`winget install --id Gyan.FFmpeg -e --scope user`); `window_cua.py` automatically discovers `ffmpeg`/`ffprobe` in `PATH` and `%LOCALAPPDATA%\Microsoft\WinGet\Links` / `Packages` even before restarting the shell, and gracefully falls back to Windows Media Foundation (`IMFSinkWriter` / `IMFSourceReader`) when `ffmpeg` is absent.
- **Linux (X11 and Wayland):**
  - On **X11**, ensure `DISPLAY` is set and standard window utilities (`wmctrl`, ImageMagick `import`, `xdotool`, `xprintidle`, `xclip`) or AT-SPI2 are accessible, or launch an isolated `Xvfb` display for agent-owned GUI tasks.
  - On **Wayland**, enable AT-SPI2 accessibility (`org.a11y.Bus`), approve the `xdg-desktop-portal` ScreenCast/RemoteDesktop prompt for the session, or run the target application inside an isolated nested compositor.

## 4. Fallback when a harness lacks native computer use

If the active harness has no built-in computer-use driver and the local script needs an external bridge for a specific workflow:

- Search the active harness's official documentation once using native web search for its supported computer-use, desktop control, or local browser-bridge configuration.
- Prefer official built-in toggles, OS-native APIs, or lightweight standard-library scripts over heavy third-party daemons. Never install packages or alter global harness configuration without explicit user approval.
