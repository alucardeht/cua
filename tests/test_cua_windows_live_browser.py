"""Opt-in live isolated Chrome/Edge regression suite for the Windows CUA MCP server.

Run explicitly with:
    $env:CUA_LIVE_BROWSER_TESTS='1'; python -m unittest mcp/cua/tests/test_cua_windows_live_browser.py -v

Guarantees:
- Never touches any user personal Chrome/Edge/Vivaldi window.
- Always launches an isolated disposable Chrome/Edge instance with a fresh temporary
  `--user-data-dir` serving a local HTTP fixture on 127.0.0.1, WITHOUT special
  `--force-renderer-accessibility` flags, and terminates it cleanly in `finally`.
- Exercises the full Windows live validation gate: cold observe, tab switch +
  `already_selected`, delayed SPA `#root` portal single-click, ARIA combobox,
  populated + empty `<select>`, unfocused/occluded 7-field form typing benchmark,
  strict 1-char typo rejection + `submit` Return gating, offscreen `cua_observe` +
  `scroll_to`, 1-call async modal with `--- AX DIFF` byte reduction, and cooperative
  `agent_id` lease conflict isolation.
"""

from __future__ import annotations

import ctypes
import ctypes.wintypes
import http.server
import json
import os
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path


_HERE = Path(__file__).resolve()
_CANDIDATE_ROOTS = [p for p in (_HERE.parents[1], _HERE.parents[3] if len(_HERE.parents) > 3 else _HERE.parents[-1])]
MCP_WIN_SCRIPT = next(
    (
        root / "mcp" / "cua" / "windows" / "cua_windows_mcp.py"
        for root in _CANDIDATE_ROOTS
        if (root / "mcp" / "cua" / "windows" / "cua_windows_mcp.py").is_file()
    ),
    _HERE.parents[1] / "windows" / "cua_windows_mcp.py",
)

CHROME_WIN_CANDIDATES = [
    r"C:\Program Files\Google\Chrome\Application\chrome.exe",
    r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
    r"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
    r"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
]


def find_windows_browser() -> str | None:
    env_bin = os.environ.get("CUA_LIVE_BROWSER_BIN", "").strip()
    cands = ([env_bin] if env_bin else []) + CHROME_WIN_CANDIDATES
    for c in cands:
        if c and Path(c).is_file():
            return c
    return None


FIXTURE_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<title>CUA Win Live Fixture</title>
<style>
  body { font-family: "Segoe UI", sans-serif; margin: 20px; background: #f8fafc; color: #0f172a; }
  .row { margin: 8px 0; display: flex; gap: 10px; align-items: center; flex-wrap: wrap; }
  button, select, input, textarea { font-size: 14px; padding: 5px 8px; }
  #portal-menu { position: fixed; left: 260px; top: 80px; background: #fff; border: 2px solid #0284c7; padding: 8px; z-index: 9999; }
  #aria-listbox { position: fixed; left: 260px; top: 180px; background: #fff; border: 2px solid #16a34a; padding: 8px; z-index: 9999; }
  #async-modal { position: fixed; left: 320px; top: 140px; background: #fff; border: 2px solid #7c3aed; padding: 14px; z-index: 9999; }
  .spacer { height: 950px; }
</style>
</head>
<body>
<div id="root">
  <h1>CUA Windows Live Fixture</h1>
  <div class="row">
    <button id="delayed-trigger" type="button">Open Delayed Menu</button>
    <span id="click-counter" aria-label="Click Count">clicks=0</span>
    <span id="portal-status" aria-label="Portal Status">portal=closed</span>
    <button id="modal-trigger" type="button">Open Async Modal</button>
    <span id="modal-status" aria-label="Modal Status">modal=idle</span>
  </div>
  <div class="row">
    <button id="aria-combo" role="combobox" aria-expanded="false" aria-controls="aria-listbox" type="button">AriaCombo: None</button>
    <span id="aria-status" aria-label="Aria Status">aria=none</span>
    <label for="sel-pop">Populated Select</label>
    <select id="sel-pop" aria-label="Populated Select">
      <option value="alpha">Alpha</option>
      <option value="beta">Beta</option>
      <option value="gamma">Gamma</option>
    </select>
    <span id="sel-pop-status">pop=alpha:0</span>
    <label for="sel-empty">Empty Initial Select</label>
    <select id="sel-empty" aria-label="Empty Initial Select">
      <option value="">-- Choose Language --</option>
      <option value="en">English</option>
      <option value="pt">Portuguese</option>
    </select>
    <span id="sel-empty-status">empty=:0</span>
  </div>
  <div class="row">
    <input id="f1" aria-label="Field 1" type="text" style="width: 240px;" />
    <input id="f2" aria-label="Field 2" type="text" style="width: 240px;" />
    <input id="f3" aria-label="Field 3" type="text" style="width: 240px;" />
    <input id="f4" aria-label="Field 4" type="text" style="width: 240px;" />
  </div>
  <div class="row">
    <input id="f5" aria-label="Field 5" type="text" style="width: 240px;" />
    <input id="f6" aria-label="Field 6" type="text" style="width: 240px;" />
    <textarea id="f7" aria-label="Field 7" rows="2" cols="34"></textarea>
  </div>
  <form id="typo-form" class="row" onsubmit="event.preventDefault(); window.__typoSubmits += 1; document.getElementById('typo-submit-status').textContent = 'submits=' + window.__typoSubmits;">
    <label for="typo-input">Corrupting Input</label>
    <input id="typo-input" aria-label="Corrupting Input" type="text" style="width: 460px;" />
    <span id="typo-submit-status">submits=0</span>
  </form>
  <div class="spacer"></div>
  <div class="row">
    <button id="bottom-btn" type="button">Bottom Confirm Button</button>
    <span id="bottom-status">bottom=idle</span>
  </div>
</div>
<script>
  let clickCount = 0;
  let portalOpen = false;
  let portalNode = null;
  document.getElementById('delayed-trigger').addEventListener('click', () => {
    clickCount += 1;
    document.getElementById('click-counter').textContent = 'clicks=' + clickCount;
    if (portalOpen) {
      portalOpen = false;
      if (portalNode) { portalNode.remove(); portalNode = null; }
      document.getElementById('portal-status').textContent = 'portal=closed';
      return;
    }
    setTimeout(() => {
      portalOpen = true;
      portalNode = document.createElement('div');
      portalNode.id = 'portal-menu';
      portalNode.setAttribute('role', 'menu');
      const item = document.createElement('div');
      item.setAttribute('role', 'menuitem');
      item.tabIndex = 0;
      item.textContent = 'Portal Export CSV';
      item.addEventListener('click', () => {
        document.getElementById('portal-status').textContent = 'portal=exported';
        portalOpen = false;
        if (portalNode) { portalNode.remove(); portalNode = null; }
      });
      portalNode.appendChild(item);
      document.body.appendChild(portalNode);
      document.getElementById('portal-status').textContent = 'portal=open';
    }, 150);
  });

  let modalNode = null;
  document.getElementById('modal-trigger').addEventListener('click', () => {
    setTimeout(() => {
      if (modalNode) return;
      modalNode = document.createElement('div');
      modalNode.id = 'async-modal';
      modalNode.setAttribute('role', 'dialog');
      const title = document.createElement('div');
      title.textContent = 'Confirm Async Action';
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.textContent = 'Approve Async Modal';
      btn.addEventListener('click', () => {
        document.getElementById('modal-status').textContent = 'modal=approved';
        if (modalNode) { modalNode.remove(); modalNode = null; }
      });
      modalNode.appendChild(title);
      modalNode.appendChild(btn);
      document.body.appendChild(modalNode);
    }, 140);
  });

  let ariaOpen = false;
  let ariaBox = null;
  const ariaBtn = document.getElementById('aria-combo');
  ariaBtn.addEventListener('click', () => {
    if (ariaOpen) {
      ariaOpen = false;
      ariaBtn.setAttribute('aria-expanded', 'false');
      if (ariaBox) { ariaBox.remove(); ariaBox = null; }
      return;
    }
    ariaOpen = true;
    ariaBtn.setAttribute('aria-expanded', 'true');
    ariaBox = document.createElement('div');
    ariaBox.id = 'aria-listbox';
    ariaBox.setAttribute('role', 'listbox');
    for (const label of ['Option Red', 'Option Blue']) {
      const opt = document.createElement('div');
      opt.setAttribute('role', 'option');
      opt.textContent = label;
      opt.addEventListener('click', () => {
        ariaBtn.textContent = 'AriaCombo: ' + label;
        document.getElementById('aria-status').textContent = 'aria=' + label;
        ariaOpen = false;
        ariaBtn.setAttribute('aria-expanded', 'false');
        if (ariaBox) { ariaBox.remove(); ariaBox = null; }
      });
      ariaBox.appendChild(opt);
    }
    document.body.appendChild(ariaBox);
  });

  let popChanges = 0;
  document.getElementById('sel-pop').addEventListener('change', (e) => {
    popChanges += 1;
    document.getElementById('sel-pop-status').textContent = 'pop=' + e.target.value + ':' + popChanges;
  });

  let emptyChanges = 0;
  document.getElementById('sel-empty').addEventListener('change', (e) => {
    emptyChanges += 1;
    document.getElementById('sel-empty-status').textContent = 'empty=' + e.target.value + ':' + emptyChanges;
  });

  window.__typoSubmits = 0;
  const typoEl = document.getElementById('typo-input');
  typoEl.addEventListener('input', () => {
    const v = typoEl.value;
    if (v.length >= 45 && v.includes('peaceful')) {
      typoEl.value = v.replace('peaceful', 'peXceful');
    }
  });

  document.getElementById('bottom-btn').addEventListener('click', () => {
    document.getElementById('bottom-status').textContent = 'bottom=confirmed';
  });
</script>
</body>
</html>
"""

TAB2_HTML = """<!doctype html>
<html lang="en">
<head><meta charset="utf-8" /><title>CUA Win Second Tab</title></head>
<body><h1>Second Tab Ready</h1><button type="button">Tab Two Button</button></body>
</html>
"""


class _FixtureHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        html_src = TAB2_HTML if "tab2" in self.path else FIXTURE_HTML
        body = html_src.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        return


class _ReusableTCPServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True


@unittest.skipUnless(
    sys.platform == "win32"
    and os.environ.get("CUA_LIVE_BROWSER_TESTS") == "1"
    and MCP_WIN_SCRIPT.is_file()
    and find_windows_browser(),
    "Opt-in live Windows browser test: set CUA_LIVE_BROWSER_TESTS=1 on Windows with Chrome/Edge",
)
class LiveIsolatedWindowsBrowserRegressionTests(unittest.TestCase):
    def _rpc(self, proc, req_id, method, params=None):
        msg = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()
        line = proc.stdout.readline()
        self.assertTrue(line, f"EOF waiting for response to {method}")
        return json.loads(line)

    def test_windows_isolated_browser_full_parity_and_occluded_gate(self):
        browser_bin = find_windows_browser()
        server = _ReusableTCPServer(("127.0.0.1", 0), _FixtureHandler)
        port = server.server_address[1]
        threading.Thread(target=server.serve_forever, daemon=True).start()

        profile_dir = tempfile.mkdtemp(prefix="cua-win-live-browser-")
        coord_dir = tempfile.mkdtemp(prefix="cua-win-live-coord-")
        browser_proc = None
        mcp_proc = None
        prior_fg = int(ctypes.windll.user32.GetForegroundWindow() or 0)
        try:
            url1 = f"http://127.0.0.1:{port}/fixture.html"
            url2 = f"http://127.0.0.1:{port}/tab2.html"
            browser_proc = subprocess.Popen(
                [
                    browser_bin,
                    f"--user-data-dir={profile_dir}",
                    "--no-first-run",
                    "--no-default-browser-check",
                    "--disable-default-apps",
                    "--disable-sync",
                    "--window-size=1280,820",
                    "--window-position=80,80",
                    url1,
                    url2,
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

            env = {**os.environ, "CUA_DISABLE_OVERLAY": "1", "CUA_COORD_DIR": coord_dir}
            mcp_proc = subprocess.Popen(
                [sys.executable, str(MCP_WIN_SCRIPT), "--mcp"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                bufsize=1,
                env=env,
            )
            self._rpc(
                mcp_proc,
                1,
                "initialize",
                {
                    "protocolVersion": "2025-03-26",
                    "capabilities": {},
                    "clientInfo": {"name": "win-live-regression", "version": "1.0"},
                },
            )

            # Locate isolated browser window
            wid = None
            req_id = 10
            deadline = time.monotonic() + 18.0
            while time.monotonic() < deadline:
                req_id += 1
                resp = self._rpc(mcp_proc, req_id, "tools/call", {"name": "cua_windows", "arguments": {}})
                txt = resp["result"]["content"][0]["text"]
                for ln in txt.splitlines():
                    if "CUA Win Live Fixture" in ln or "CUA Win Second Tab" in ln:
                        for tok in ln.split():
                            if tok.startswith("wid="):
                                wid = int(tok.split("=", 1)[1])
                                break
                    if wid:
                        break
                if wid:
                    break
                time.sleep(0.25)
            self.assertIsNotNone(wid, "Isolated Windows browser window did not appear")

            # Restore prior foreground window so subsequent actions run unfocused/occluded
            if prior_fg and prior_fg != wid:
                try:
                    ctypes.windll.user32.SetForegroundWindow(ctypes.wintypes.HWND(prior_fg))
                    time.sleep(0.15)
                except Exception:
                    pass

            # S1-S2: Cold observe without --force-renderer-accessibility + tab switch + already_selected
            obs_text = ""
            ax_deadline = time.monotonic() + 12.0
            while time.monotonic() < ax_deadline:
                req_id += 1
                obs = self._rpc(
                    mcp_proc,
                    req_id,
                    "tools/call",
                    {"name": "cua_observe", "arguments": {"window_id": wid, "image": False, "agent_id": "win-suite"}},
                )
                obs_text = obs["result"]["content"][0]["text"]
                if "CUA Win Live Fixture" in obs_text and ("Open Delayed Menu" in obs_text or "Tab Two Button" in obs_text):
                    break
                time.sleep(0.25)
            self.assertIn("CUA Win Live Fixture", obs_text, obs_text)

            # Switch to Fixture tab and verify second click reports already_selected
            req_id += 1
            tab_act = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "win-suite",
                        "allow_activate": False,
                        "actions": [
                            {"type": "click", "query": "CUA Win Live Fixture", "role": "tab"},
                            {"type": "wait_text", "query": "Open Delayed Menu", "ms": 2500},
                            {"type": "click", "query": "CUA Win Live Fixture", "role": "tab"},
                        ],
                        "observe_after": True,
                        "ax_mode": "full",
                        "image": "never",
                    },
                },
            )
            tab_txt = tab_act["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", tab_txt, tab_txt)
            self.assertIn("tier=already_selected", tab_txt, tab_txt)

            # S3: Single click opens delayed SPA portal outside #root without double-click
            req_id += 1
            portal_act = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "win-suite",
                        "allow_activate": False,
                        "actions": [
                            {"type": "click", "query": "Open Delayed Menu", "role": "button"},
                            {"type": "wait_text", "query": "Portal Export CSV", "ms": 2000},
                            {"type": "click", "query": "Portal Export CSV"},
                            {"type": "wait_text", "query": "portal=exported", "ms": 1500},
                        ],
                        "observe_after": True,
                        "ax_mode": "full",
                        "image": "never",
                    },
                },
            )
            portal_txt = portal_act["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", portal_txt, portal_txt)
            self.assertIn("clicks=1", portal_txt, portal_txt)
            self.assertIn("portal=exported", portal_txt, portal_txt)

            # S4: ARIA combobox + populated & empty native HTML <select>
            req_id += 1
            sel_act = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "win-suite",
                        "allow_activate": False,
                        "actions": [
                            {"type": "select", "query": "AriaCombo", "option": "Option Blue"},
                            {"type": "wait_text", "query": "aria=Option Blue", "ms": 1500},
                            {"type": "select", "query": "Populated Select", "option": "Gamma"},
                            {"type": "select", "query": "Empty Initial Select", "option": "Portuguese"},
                            {"type": "wait_text", "query": "empty=pt:1", "ms": 1500},
                        ],
                        "observe_after": True,
                        "ax_mode": "full",
                        "image": "never",
                    },
                },
            )
            sel_txt = sel_act["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", sel_txt, sel_txt)
            self.assertIn("aria=Option Blue", sel_txt, sel_txt)
            self.assertIn("pop=gamma:1", sel_txt, sel_txt)
            self.assertIn("empty=pt:1", sel_txt, sel_txt)

            # S5: Single-batch 7-field form typing benchmark (7/7 verified readback, allow_activate=False)
            t_form0 = time.perf_counter()
            req_id += 1
            form_act = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "win-suite",
                        "allow_activate": False,
                        "actions": [
                            {"type": "type", "query": "Field 1", "value": "Alpha Field Value"},
                            {"type": "type", "query": "Field 2", "value": "Beta 2026-12-13"},
                            {"type": "type", "query": "Field 3", "value": "Gamma: Punctuation!"},
                            {"type": "type", "query": "Field 4", "value": "Delta #42"},
                            {"type": "type", "query": "Field 5", "value": "Epsilon Quiet Input"},
                            {"type": "type", "query": "Field 6", "value": "Zeta Verified"},
                            {"type": "type", "query": "Field 7", "value": "Line one.\nLine two."},
                        ],
                        "observe_after": True,
                        "ax_mode": "full",
                        "image": "never",
                    },
                },
            )
            form_ms = (time.perf_counter() - t_form0) * 1000.0
            form_txt = form_act["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", form_txt, form_txt)
            self.assertEqual(form_txt.count("tier=tier3_win32_type_verified"), 7, form_txt)
            print(f"\n[cua Win Live] 7-field background form verified in {form_ms:.1f}ms")

            # S6: Strict 1-char middle typo rejection + submit Return withheld + negative target_not_found/lease conflict
            typo_target = "The quick brown fox jumps over the lazy dog in a peaceful meadow."
            req_id += 1
            typo_act = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "win-suite",
                        "allow_activate": False,
                        "actions": [
                            {"type": "type", "query": "Corrupting Input", "value": typo_target, "submit": True},
                            {"type": "click", "query": "Open Delayed Menu"},
                        ],
                        "observe_after": True,
                        "ax_mode": "full",
                        "image": "never",
                    },
                },
            )
            typo_txt = typo_act["result"]["content"][0]["text"]
            self.assertIn("any_failed=true", typo_txt, typo_txt)
            self.assertIn("diff_at=", typo_txt, typo_txt)
            self.assertIn("submits=0", typo_txt, typo_txt)
            self.assertIn("skipped_after_failure", typo_txt, typo_txt)

            req_id += 1
            miss_act = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "win-suite",
                        "allow_activate": False,
                        "actions": [
                            {"type": "click", "query": "Nonexistent Ghost Control"},
                            {"type": "wait_ms", "ms": 50},
                        ],
                        "observe_after": False,
                        "image": "never",
                    },
                },
            )
            miss_txt = miss_act["result"]["content"][0]["text"]
            self.assertIn("tier=target_not_found", miss_txt, miss_txt)
            self.assertIn("tier=skipped_after_failure", miss_txt, miss_txt)

            req_id += 1
            lease_act = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "other-intruder-agent",
                        "actions": [{"type": "click", "x": 100, "y": 100}],
                        "observe_after": False,
                        "image": "never",
                    },
                },
            )
            self.assertIn("WINDOW LEASE CONFLICT", lease_act["result"]["content"][0]["text"])

            # S7: Offscreen cua_observe query + scroll_to bottom button + click + scroll back up
            req_id += 1
            obs_off = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_observe",
                    "arguments": {"window_id": wid, "image": False, "query": "Bottom Confirm Button", "agent_id": "win-suite"},
                },
            )
            off_txt = obs_off["result"]["content"][0]["text"]
            self.assertIn("OFFSCREEN MATCHES", off_txt, off_txt)
            self.assertIn("offscreen(below)", off_txt, off_txt)

            req_id += 1
            bottom_act = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "win-suite",
                        "allow_activate": False,
                        "actions": [
                            {"type": "scroll_to", "query": "Bottom Confirm Button"},
                            {"type": "click", "query": "Bottom Confirm Button", "role": "button"},
                            {"type": "wait_text", "query": "bottom=confirmed", "ms": 1500},
                            {"type": "scroll_to", "query": "Open Async Modal"},
                        ],
                        "observe_after": True,
                        "ax_mode": "full",
                        "image": "never",
                    },
                },
            )
            bottom_txt = bottom_act["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", bottom_txt, bottom_txt)
            self.assertIn("Open Async Modal", bottom_txt, bottom_txt)

            # S8: 1-call async modal flow confirming --- AX DIFF byte reduction vs ax_mode=full
            req_id += 1
            obs_full = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {"name": "cua_observe", "arguments": {"window_id": wid, "image": False, "agent_id": "win-suite"}},
            )
            full_len = len(obs_full["result"]["content"][0]["text"])

            req_id += 1
            modal_act = self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "win-suite",
                        "allow_activate": False,
                        "actions": [
                            {"type": "click", "query": "Open Async Modal", "role": "button"},
                            {"type": "wait_text", "query": "Approve Async Modal", "ms": 2000},
                            {"type": "click", "query": "Approve Async Modal", "role": "button"},
                            {"type": "wait_gone", "query": "Approve Async Modal", "ms": 2000},
                        ],
                        "observe_after": True,
                        "ax_mode": "auto",
                        "image": "never",
                    },
                },
            )
            modal_txt = modal_act["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", modal_txt, modal_txt)
            self.assertIn("--- AX DIFF", modal_txt, modal_txt)
            self.assertIn("modal=approved", modal_txt, modal_txt)
            self.assertLess(len(modal_txt), full_len, f"Expected AX DIFF ({len(modal_txt)}B) smaller than full ({full_len}B)")
            print(f"[cua Win Live] async modal AX DIFF={len(modal_txt)}B vs full={full_len}B")

            req_id += 1
            self._rpc(
                mcp_proc,
                req_id,
                "tools/call",
                {"name": "cua_close_stream", "arguments": {"window_id": wid, "agent_id": "win-suite"}},
            )
        finally:
            if mcp_proc is not None:
                try:
                    if mcp_proc.stdin and not mcp_proc.stdin.closed:
                        mcp_proc.stdin.close()
                    mcp_proc.wait(timeout=5)
                except Exception:
                    mcp_proc.kill()
                if mcp_proc.stdout and not mcp_proc.stdout.closed:
                    mcp_proc.stdout.close()
                if mcp_proc.stderr and not mcp_proc.stderr.closed:
                    mcp_proc.stderr.close()
            if browser_proc is not None:
                try:
                    subprocess.run(
                        ["taskkill", "/PID", str(browser_proc.pid), "/T", "/F"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        timeout=5,
                        check=False,
                    )
                except Exception:
                    try:
                        browser_proc.kill()
                    except Exception:
                        pass
                try:
                    browser_proc.wait(timeout=5)
                except Exception:
                    pass
            server.shutdown()
            server.server_close()
            shutil.rmtree(profile_dir, ignore_errors=True)
            shutil.rmtree(coord_dir, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
