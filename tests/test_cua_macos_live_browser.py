"""Opt-in live isolated Chrome regression suite for the compiled macOS CUA binary.

Run explicitly with:
    CUA_LIVE_BROWSER_TESTS=1 python3 -m unittest mcp/cua/tests/test_cua_macos_live_browser.py -v

Guarantees:
- Never touches any user personal Chrome/Vivaldi/Safari window.
- Always launches an isolated disposable Chrome instance with a fresh temporary
  `--user-data-dir` serving a local HTTP fixture on 127.0.0.1, and terminates it
  in `finally`.
"""

from __future__ import annotations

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
import unittest.mock
from pathlib import Path


_HERE = Path(__file__).resolve()
_CANDIDATE_ROOTS = [p for p in (_HERE.parents[1], _HERE.parents[3] if len(_HERE.parents) > 3 else _HERE.parents[-1])]
SKILLS_SCRIPTS_DIR = next(
    (root / "skills" / "computer-use" / "scripts" for root in _CANDIDATE_ROOTS if (root / "skills" / "computer-use" / "scripts" / "window_cua.py").is_file()),
    _HERE.parents[1] / "skills" / "computer-use" / "scripts",
)
if str(SKILLS_SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SKILLS_SCRIPTS_DIR))

import window_cua  # noqa: E402


CHROME_CANDIDATES = [
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
    "/Applications/Chromium.app/Contents/MacOS/Chromium",
    "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
]


def find_cua_binary() -> str | None:
    env_bin = os.environ.get("CUA_BIN", "").strip()
    cands = ([Path(env_bin).expanduser()] if env_bin else []) + [
        _HERE.parents[1] / "bin" / "cua",
        Path.home() / ".agents" / "bin" / "cua",
        Path.home() / ".local" / "bin" / "cua",
    ]
    for c in cands:
        if c.is_file() and os.access(c, os.X_OK):
            return str(c)
    return None


def find_chrome_binary() -> str | None:
    for c in CHROME_CANDIDATES:
        if Path(c).is_file() and os.access(c, os.X_OK):
            return c
    return None


FIXTURE_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<title>CUA Live Regression Fixture</title>
<style>
  body { font-family: -apple-system, sans-serif; margin: 24px; background: #f8fafc; color: #0f172a; }
  .row { margin: 12px 0; display: flex; gap: 12px; align-items: center; }
  button, select, input, textarea { font-size: 15px; padding: 6px 10px; }
  #portal-menu { position: fixed; left: 260px; top: 80px; background: #fff; border: 2px solid #0284c7; padding: 8px; box-shadow: 0 6px 20px rgba(0,0,0,0.2); z-index: 9999; }
  #aria-listbox { position: fixed; left: 260px; top: 180px; background: #fff; border: 2px solid #16a34a; padding: 8px; z-index: 9999; }
  .spacer { height: 950px; }
</style>
</head>
<body>
<div id="root">
  <h1>CUA Live Fixture</h1>
  <div class="row">
    <button id="delayed-trigger" type="button">Open Delayed Menu</button>
    <span id="click-counter" aria-label="Click Count">clicks=0</span>
    <span id="portal-status" aria-label="Portal Status">portal=closed</span>
  </div>
  <div class="row">
    <button id="aria-combo" role="combobox" aria-expanded="false" aria-controls="aria-listbox" type="button">AriaCombo: None</button>
    <span id="aria-status" aria-label="Aria Status">aria=none</span>
  </div>
  <div class="row">
    <label for="sel-pop">Populated Select</label>
    <select id="sel-pop" aria-label="Populated Select">
      <option value="alpha">Alpha</option>
      <option value="beta">Beta</option>
      <option value="gamma">Gamma</option>
    </select>
    <span id="sel-pop-status">pop=alpha:0</span>
  </div>
  <div class="row">
    <label for="sel-empty">Empty Initial Select</label>
    <select id="sel-empty" aria-label="Empty Initial Select">
      <option value="">-- Choose Language --</option>
      <option value="en">English</option>
      <option value="pt">Portuguese</option>
    </select>
    <span id="sel-empty-status">empty=:0</span>
  </div>
  <div class="row">
    <label for="text-input">Book Title</label>
    <input id="text-input" aria-label="Book Title" type="text" style="width: 480px;" />
  </div>
  <div class="row">
    <label for="text-area">Book Description</label>
    <textarea id="text-area" aria-label="Book Description" rows="3" cols="54"></textarea>
  </div>
  <form id="typo-form" class="row" onsubmit="event.preventDefault(); window.__typoSubmits += 1; document.getElementById('typo-submit-status').textContent = 'submits=' + window.__typoSubmits;">
    <label for="typo-input">Corrupting Input</label>
    <input id="typo-input" aria-label="Corrupting Input" type="text" style="width: 480px;" />
    <span id="typo-submit-status">submits=0</span>
  </form>
  <div class="row" id="delayed-row">
    <button id="spawn-delayed-btn" type="button">Spawn Delayed Input</button>
    <span id="delayed-status">delayed=idle</span>
  </div>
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

  // Simulates a 1-character middle typo injected mid-typing so strict readback must catch it
  window.__typoSubmits = 0;
  const typoEl = document.getElementById('typo-input');

  document.getElementById('spawn-delayed-btn').addEventListener('click', () => {
    if (document.getElementById('delayed-async-input')) return;
    setTimeout(() => {
      const row = document.getElementById('delayed-row');
      const inp = document.createElement('input');
      inp.id = 'delayed-async-input';
      inp.type = 'text';
      inp.setAttribute('aria-label', 'Delayed Async Input');
      const btn = document.createElement('button');
      btn.id = 'confirm-delayed-btn';
      btn.type = 'button';
      btn.textContent = 'Confirm Delayed';
      btn.addEventListener('click', () => {
        document.getElementById('delayed-status').textContent = 'delayed=' + inp.value;
      });
      row.appendChild(inp);
      row.appendChild(btn);
    }, 260);
  });
  typoEl.addEventListener('input', () => {
    const v = typoEl.value;
    if (v.length >= 45 && v.includes('peaceful')) {
      typoEl.value = v.replace('peaceful', 'peXceful');
    }
  });

  document.getElementById('bottom-btn').addEventListener('click', () => {
    document.getElementById('bottom-status').textContent = 'bottom=confirmed';
  });

  window.__state = () => ({
    clicks: clickCount,
    portal: document.getElementById('portal-status').textContent,
    aria: document.getElementById('aria-status').textContent,
    selPop: document.getElementById('sel-pop-status').textContent,
    selEmpty: document.getElementById('sel-empty-status').textContent,
    title: document.getElementById('text-input').value,
    desc: document.getElementById('text-area').value,
    typo: document.getElementById('typo-input').value,
    bottom: document.getElementById('bottom-status').textContent,
  });
</script>
</body>
</html>
"""


class _QuietFixtureHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = FIXTURE_HTML.encode("utf-8")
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
    sys.platform == "darwin"
    and os.environ.get("CUA_LIVE_BROWSER_TESTS") == "1"
    and find_cua_binary()
    and find_chrome_binary(),
    "Opt-in live Chrome test: set CUA_LIVE_BROWSER_TESTS=1 on macOS with Chrome and compiled cua binary",
)
class LiveIsolatedChromeMacOSRegressionTests(unittest.TestCase):
    def _rpc(self, proc, req_id, method, params=None):
        msg = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()
        line = proc.stdout.readline()
        self.assertTrue(line, f"EOF waiting for response to {method}")
        return json.loads(line)

    def test_isolated_chrome_single_click_portal_selects_bg_typing_strict_typo_and_cli_lease(self):
        cua_bin = find_cua_binary()
        chrome_bin = find_chrome_binary()
        server = _ReusableTCPServer(("127.0.0.1", 0), _QuietFixtureHandler)
        port = server.server_address[1]
        srv_thread = threading.Thread(target=server.serve_forever, daemon=True)
        srv_thread.start()

        profile_dir = tempfile.mkdtemp(prefix="cua-live-chrome-")
        coord_dir = tempfile.mkdtemp(prefix="cua-live-coord-")
        chrome_proc = None
        mcp_proc = None
        try:
            url = f"http://127.0.0.1:{port}/fixture.html"
            chrome_proc = subprocess.Popen(
                [
                    chrome_bin,
                    f"--user-data-dir={profile_dir}",
                    "--no-first-run",
                    "--no-default-browser-check",
                    "--disable-default-apps",
                    "--disable-sync",
                    "--force-renderer-accessibility",
                    "--window-size=1280,820",
                    "--window-position=80,80",
                    url,
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

            env = {**os.environ, "CUA_DISABLE_OVERLAY": "1", "CUA_COORD_DIR": coord_dir, "CUA_BIN": cua_bin}
            mcp_proc = subprocess.Popen(
                [cua_bin, "--mcp"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
                env=env,
            )
            self._rpc(mcp_proc, 1, "initialize", {
                "protocolVersion": "2025-03-26",
                "capabilities": {},
                "clientInfo": {"name": "live-regression", "version": "1.0"},
            })

            # Wait for isolated Chrome window with fixture title
            wid = None
            req_id = 10
            deadline = time.monotonic() + 15.0
            while time.monotonic() < deadline:
                req_id += 1
                resp = self._rpc(mcp_proc, req_id, "tools/call", {"name": "cua_windows", "arguments": {}})
                txt = resp["result"]["content"][0]["text"]
                for ln in txt.splitlines():
                    if f"pid={chrome_proc.pid}" in ln or "CUA Live Regression Fixture" in ln:
                        for tok in ln.split():
                            if tok.startswith("wid="):
                                wid = int(tok.split("=", 1)[1])
                                break
                    if wid:
                        break
                if wid:
                    break
                time.sleep(0.25)
            self.assertIsNotNone(wid, "Isolated Chrome fixture window did not appear")

            # Wait for AXWebArea to populate with Open Delayed Menu button
            obs_text = ""
            ax_deadline = time.monotonic() + 10.0
            while time.monotonic() < ax_deadline:
                req_id += 1
                obs = self._rpc(mcp_proc, req_id, "tools/call", {
                    "name": "cua_observe",
                    "arguments": {"window_id": wid, "image": False, "agent_id": "live-suite"},
                })
                obs_text = obs["result"]["content"][0]["text"]
                if "Open Delayed Menu" in obs_text:
                    break
                time.sleep(0.25)
            self.assertIn("Open Delayed Menu", obs_text, f"Fixture AX did not populate:\n{obs_text}")

            # 1 & 2. Single click opens delayed SPA portal outside #root without double-clicking (clicks MUST be 1, never 2!)
            req_id += 1
            act_portal = self._rpc(mcp_proc, req_id, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "agent_id": "live-suite",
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
            })
            portal_txt = act_portal["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", portal_txt, portal_txt)
            self.assertIn("clicks=1", portal_txt, f"Expected single click (clicks=1), got:\n{portal_txt}")
            self.assertIn("portal=exported", portal_txt, portal_txt)

            # 3. Custom ARIA combobox select opens once and chooses Option Blue
            req_id += 1
            act_aria = self._rpc(mcp_proc, req_id, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "agent_id": "live-suite",
                    "actions": [
                        {"type": "select", "query": "AriaCombo", "option": "Option Blue"},
                        {"type": "wait_text", "query": "aria=Option Blue", "ms": 1500},
                    ],
                    "observe_after": True,
                    "ax_mode": "full",
                    "image": "never",
                },
            })
            aria_txt = act_aria["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", aria_txt, aria_txt)
            self.assertIn("aria=Option Blue", aria_txt, aria_txt)

            # 4. Native HTML <select> BOTH populated AND empty initial <option value=""> commit + fire change event
            req_id += 1
            act_selects = self._rpc(mcp_proc, req_id, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "agent_id": "live-suite",
                    "actions": [
                        {"type": "select", "query": "Populated Select", "option": "Gamma"},
                        {"type": "select", "query": "Empty Initial Select", "option": "Portuguese"},
                        {"type": "wait_text", "query": "empty=pt:1", "ms": 1500},
                    ],
                    "observe_after": True,
                    "ax_mode": "full",
                    "image": "never",
                },
            })
            sel_txt = act_selects["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", sel_txt, sel_txt)
            self.assertIn("pop=gamma:1", sel_txt, sel_txt)
            self.assertIn("empty=pt:1", sel_txt, sel_txt)

            # 5. Background typing WITHOUT SLSEventAuthenticationMessage into web <input> + <textarea>
            long_title = "Practical Guide to Quiet Systems: Reliable Input Without Stealing Focus!"
            multi_desc = "Paragraph one with punctuation, numbers 12345.\nParagraph two after newline."
            req_id += 1
            act_type = self._rpc(mcp_proc, req_id, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "agent_id": "live-suite",
                    "allow_activate": False,
                    "actions": [
                        {"type": "type", "query": "Book Title", "value": long_title},
                        {"type": "type", "query": "Book Description", "value": multi_desc},
                    ],
                    "observe_after": True,
                    "ax_mode": "full",
                    "image": "never",
                },
            })
            type_txt = act_type["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", type_txt, f"Background web typing failed without auth msg:\n{type_txt}")
            self.assertIn("Practical Guide to Quiet Systems", type_txt, type_txt)

            # 6. Strict readback catches a 1-character middle typo AND withholds Return even when submit=True
            typo_target = "The quick brown fox jumps over the lazy dog in a peaceful meadow."
            req_id += 1
            act_typo = self._rpc(mcp_proc, req_id, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "agent_id": "live-suite",
                    "allow_activate": False,
                    "actions": [
                        {"type": "type", "query": "Corrupting Input", "value": typo_target, "submit": True},
                    ],
                    "observe_after": True,
                    "ax_mode": "full",
                    "image": "never",
                },
            })
            typo_txt = act_typo["result"]["content"][0]["text"]
            self.assertIn("any_failed=true", typo_txt, f"Expected strict typo rejection, got:\n{typo_txt}")
            self.assertIn("diff_at=", typo_txt, typo_txt)
            self.assertIn("submits=0", typo_txt, f"Return must be withheld on corrupted readback:\n{typo_txt}")

            # 7. Adaptive wait_for_ms + optional:true + overlay annotate in ONE zero-wait_ms batch
            req_id += 1
            act_adaptive = self._rpc(mcp_proc, req_id, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "agent_id": "live-suite",
                    "allow_activate": False,
                    "actions": [
                        {"type": "click", "query": "Dismiss Ghost Cookie Banner", "optional": True},
                        {"type": "click", "query": "Spawn Delayed Input", "role": "button"},
                        {"type": "type", "query": "Delayed Async Input", "value": "Zero Wait Works"},
                        {"type": "annotate", "query": "Confirm Delayed", "label": "Confirming", "ms": 600},
                        {"type": "click", "query": "Confirm Delayed", "role": "button"},
                        {"type": "wait_text", "query": "delayed=Zero Wait Works", "ms": 1500},
                    ],
                    "observe_after": True,
                    "ax_mode": "full",
                    "image": "never",
                },
            })
            adap_txt = act_adaptive["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", adap_txt, adap_txt)
            self.assertIn("tier=optional_not_found", adap_txt, adap_txt)
            self.assertIn("tier=overlay_annotate", adap_txt, adap_txt)
            self.assertIn("delayed=Zero Wait Works", adap_txt, adap_txt)

            # 8. Scroll_to reaches off-viewport bottom button and clicks it
            req_id += 1
            act_bottom = self._rpc(mcp_proc, req_id, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "agent_id": "live-suite",
                    "actions": [
                        {"type": "scroll_to", "query": "Bottom Confirm Button"},
                        {"type": "click", "query": "Bottom Confirm Button", "role": "button"},
                        {"type": "wait_text", "query": "bottom=confirmed", "ms": 1500},
                    ],
                    "observe_after": True,
                    "ax_mode": "full",
                    "image": "never",
                },
            })
            bottom_txt = act_bottom["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", bottom_txt, bottom_txt)
            self.assertIn("bottom=confirmed", bottom_txt, bottom_txt)

            # 8. CLI window_cua.py respects --agent-id lease sharing and surfaces WINDOW LEASE CONFLICT on mismatch
            with unittest.mock.patch.dict(os.environ, {"CUA_COORD_DIR": coord_dir, "CUA_BIN": cua_bin}, clear=False):
                window_cua._close_native_macos_cua_client()
                with self.assertRaises(ValueError) as lease_err:
                    window_cua.execute_batch(
                        wid,
                        [{"type": "click", "x": 100, "y": 100}],
                        mode="background",
                        agent_id="wrong-cli-agent",
                    )
                self.assertIn("WINDOW LEASE CONFLICT", str(lease_err.exception))

                ok_cli = window_cua.inspect_window(wid, mode="ax", agent_id="live-suite")
                self.assertGreaterEqual(ok_cli["element_count"], 2, ok_cli)
                self.assertTrue(
                    any("Bottom Confirm Button" in el.get("label", "") for el in ok_cli["elements"]),
                    f"Expected scrolled bottom button in CLI inspect, got: {ok_cli['elements']}",
                )
                with window_cua._scoped_agent_id("live-suite"):
                    tab_hit = window_cua.resolve_element_by_query(wid, "CUA Live Regression Fixture", role="tab", wait_ms=0)
                self.assertTrue(tab_hit.get("is_tab_chrome"), tab_hit)
                window_cua._close_native_macos_cua_client()

            req_id += 1
            self._rpc(mcp_proc, req_id, "tools/call", {
                "name": "cua_close_stream",
                "arguments": {"window_id": wid, "agent_id": "live-suite"},
            })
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
            if chrome_proc is not None:
                try:
                    chrome_proc.terminate()
                    chrome_proc.wait(timeout=5)
                except Exception:
                    chrome_proc.kill()
            server.shutdown()
            server.server_close()
            shutil.rmtree(profile_dir, ignore_errors=True)
            shutil.rmtree(coord_dir, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
