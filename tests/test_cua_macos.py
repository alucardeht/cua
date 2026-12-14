import base64
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from PIL import Image


REPO_ROOT = Path(__file__).resolve().parents[1]
BIN_CANDIDATES = [
    REPO_ROOT / "bin" / "cua",
    Path.home() / ".local" / "bin" / "cua",
    Path.home() / ".agents" / "bin" / "cua",
]


def find_cua_binary():
    env_bin = os.environ.get("CUA_BIN")
    if env_bin:
        p = Path(env_bin).expanduser()
        if p.is_file() and os.access(p, os.X_OK):
            return str(p)
    for cand in BIN_CANDIDATES:
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
    return None


@unittest.skipUnless(sys.platform == "darwin" and find_cua_binary(), "Requires macOS with compiled cua binary")
class LiveMacOSMcpIntegrationTests(unittest.TestCase):
    def test_compiled_unit_tests_key_aliases_roles_and_honest_text_matching(self):
        binary = find_cua_binary()
        proc = subprocess.run([binary, "--unit-test"], capture_output=True, text=True, timeout=10)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        res = json.loads(proc.stdout)
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["failures"], [])

    def test_self_check_reports_skylight_and_ax_capabilities(self):
        binary = find_cua_binary()
        proc = subprocess.run([binary, "--self-check"], capture_output=True, text=True, check=True, timeout=10)
        info = json.loads(proc.stdout)
        for key in (
            "ax_trusted",
            "sc_access",
            "skylight_available",
            "skylight_post_to_pid",
            "skylight_focus_without_raise",
            "skylight_auth_msg",
            "skylight_hw_capture",
            "ax_get_window",
        ):
            self.assertIn(key, info)
            self.assertIsInstance(info[key], bool)

    def _rpc(self, proc, req_id, method, params=None):
        msg = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()
        line = proc.stdout.readline()
        self.assertTrue(line, f"EOF waiting for response to {method}")
        return json.loads(line)

    def test_mcp_initialize_tools_observe_cold_warm_and_clean_exit(self):
        binary = find_cua_binary()
        coord_tmp = tempfile.TemporaryDirectory()
        self.addCleanup(coord_tmp.cleanup)
        env = {**os.environ, "CUA_DISABLE_OVERLAY": "1", "CUA_COORD_DIR": coord_tmp.name}
        proc = subprocess.Popen(
            [binary, "--mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=env,
        )
        try:
            init = self._rpc(proc, 1, "initialize", {
                "protocolVersion": "2025-03-26",
                "capabilities": {},
                "clientInfo": {"name": "unittest", "version": "1.0"},
            })
            self.assertEqual(init["result"]["serverInfo"]["name"], "cua")

            proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
            proc.stdin.flush()

            tools_resp = self._rpc(proc, 2, "tools/list")
            names = [t["name"] for t in tools_resp["result"]["tools"]]
            self.assertEqual(names, ["cua_windows", "cua_observe", "cua_act", "cua_close_stream"])

            win_resp = self._rpc(proc, 3, "tools/call", {"name": "cua_windows", "arguments": {}})
            win_text = win_resp["result"]["content"][0]["text"]
            self.assertIn("wid=", win_text)

            # Pick first visible non-tiny window
            wid = None
            for ln in win_text.splitlines()[1:]:
                for tok in ln.split():
                    if tok.startswith("wid="):
                        wid = int(tok.split("=", 1)[1])
                        break
                if wid:
                    break
            self.assertIsNotNone(wid)

            # Cold observe (AX + inline base64 JPEG via ScreenCaptureKit + unified coord_space)
            t0 = time.perf_counter()
            obs1 = self._rpc(proc, 4, "tools/call", {
                "name": "cua_observe",
                "arguments": {"window_id": wid, "image": True, "max_edge": 1280},
            })
            t1 = time.perf_counter()
            content1 = obs1["result"]["content"]
            obs1_text = content1[0]["text"]
            self.assertIn("coord_space=", obs1_text)
            self.assertNotIn(" group (", obs1_text)
            self.assertGreaterEqual(len(content1), 2)
            self.assertEqual(content1[1]["type"], "image")
            self.assertEqual(content1[1]["mimeType"], "image/jpeg")
            raw_jpg = base64.b64decode(content1[1]["data"])
            with Image.open(io.BytesIO(raw_jpg)) as im:
                self.assertLessEqual(max(im.size), 1280)

            # Warm SCStream observe + direct save_path + crop without shell scripts
            with tempfile.TemporaryDirectory() as tmpdir:
                saved_png = Path(tmpdir) / "crop.png"
                t2 = time.perf_counter()
                obs2 = self._rpc(proc, 5, "tools/call", {
                    "name": "cua_observe",
                    "arguments": {
                        "window_id": wid,
                        "image": True,
                        "max_edge": 1280,
                        "crop": [0, 0, 320, 200],
                        "save_path": str(saved_png),
                    },
                })
                t3 = time.perf_counter()
                self.assertEqual(obs2["result"]["content"][1]["type"], "image")
                self.assertIn(f"saved={saved_png}", obs2["result"]["content"][0]["text"])
                self.assertTrue(saved_png.is_file())
                with Image.open(saved_png) as crop_im:
                    self.assertEqual(crop_im.size, (320, 200))

            # Safe non-mutating batched wait_ms + native capture + collage_path
            with tempfile.TemporaryDirectory() as tmpdir2:
                collage_png = Path(tmpdir2) / "collage.png"
                t_act0 = time.perf_counter()
                act = self._rpc(proc, 6, "tools/call", {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "actions": [
                            {"type": "wait_ms", "ms": 20},
                            {"type": "capture", "crop": [0, 0, 320, 200], "label": "20%"},
                            {"type": "capture", "crop": [0, 0, 320, 200], "label": "40%"},
                        ],
                        "observe_after": False,
                        "collage_path": str(collage_png),
                        "image": "never",
                        "settle_ms": 110,
                    },
                })
                t_act_ms = (time.perf_counter() - t_act0) * 1000.0
                self.assertFalse(act["result"]["isError"])
                act_text = act["result"]["content"][0]["text"]
                self.assertIn("title=", act_text)
                self.assertIn("executed=3", act_text)
                self.assertIn(f"collage_saved={collage_png}", act_text)
                self.assertGreaterEqual(t_act_ms, 100.0)
                self.assertTrue(collage_png.is_file())
                with Image.open(collage_png) as col_im:
                    self.assertLessEqual(col_im.width, 1536)
                    self.assertGreater(col_im.width, 320)

            # Schema parity check: tools/list must match canonical mcp/cua/schema.json byte-for-byte
            canonical_schema = json.loads((REPO_ROOT / "schema.json").read_text(encoding="utf-8"))
            self.assertEqual(tools_resp["result"]["tools"], canonical_schema)
            by_name = {t["name"]: t for t in tools_resp["result"]["tools"]}
            cua_act_schema = by_name["cua_act"]
            self.assertEqual(cua_act_schema["inputSchema"]["properties"]["ax_mode"]["enum"], ["auto", "diff", "full"])
            action_items = cua_act_schema["inputSchema"]["properties"]["actions"]["items"]
            self.assertIn("properties", action_items)
            self.assertIn("scroll_to", action_items["properties"]["type"]["enum"])
            self.assertIn("tabs", by_name["cua_observe"]["inputSchema"]["properties"])
            self.assertIn("query", by_name["cua_observe"]["inputSchema"]["properties"])
            for tool_name in ("cua_windows", "cua_observe", "cua_act", "cua_close_stream"):
                self.assertIn("agent_id", by_name[tool_name]["inputSchema"]["properties"])
            self.assertIn("force", by_name["cua_close_stream"]["inputSchema"]["properties"])

            # Security gates on public --mcp:
            # 1. _cli_inspect must be rejected without --cli-bridge
            denied_cli = self._rpc(proc, 6001, "tools/call", {
                "name": "_cli_inspect",
                "arguments": {"window_id": wid},
            })
            self.assertTrue(denied_cli["result"]["isError"])

            # 2. Unsafe open_url / open_app schemes & flags must be rejected with isError=True
            for idx_u, bad_args in enumerate(
                [
                    {"open_url": "javascript:alert(1)"},
                    {"open_url": "file:///etc/passwd"},
                    {"open_url": "-a"},
                    {"open_app": "-n"},
                ],
                start=6002,
            ):
                bad_open = self._rpc(proc, idx_u, "tools/call", {"name": "cua_windows", "arguments": bad_args})
                self.assertTrue(bad_open["result"]["isError"], f"Expected isError for {bad_args}: {bad_open}")

            # 3. Unsafe save_path (.sh and symlink) must be rejected cleanly without writing target
            with tempfile.TemporaryDirectory() as tmp_sec:
                bad_sh = Path(tmp_sec) / "evil.sh"
                obs_sh = self._rpc(proc, 6010, "tools/call", {
                    "name": "cua_observe",
                    "arguments": {"window_id": wid, "image": True, "ax": False, "save_path": str(bad_sh)},
                })
                self.assertTrue(obs_sh["result"]["isError"])
                self.assertFalse(bad_sh.exists())

                real_png = Path(tmp_sec) / "real.png"
                real_png.write_bytes(b"sentinel")
                sym_png = Path(tmp_sec) / "link.png"
                sym_png.symlink_to(real_png)
                obs_sym = self._rpc(proc, 6011, "tools/call", {
                    "name": "cua_observe",
                    "arguments": {"window_id": wid, "image": True, "ax": False, "save_path": str(sym_png)},
                })
                self.assertTrue(obs_sym["result"]["isError"])
                self.assertEqual(real_png.read_bytes(), b"sentinel")

            # Non-mutating observe query filter and scroll_to missing-target check
            obs_q = self._rpc(proc, 601, "tools/call", {
                "name": "cua_observe",
                "arguments": {"window_id": wid, "image": False, "tabs": "compact", "query": "__CUA_NoMatchQuery__"},
            })
            self.assertIn("no in-view matches", obs_q["result"]["content"][0]["text"])
            bad_st = self._rpc(proc, 602, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "actions": [{"type": "scroll_to", "query": "__CUA_NoSuchScrollTarget__"}],
                    "observe_after": False,
                    "image": "never",
                    "settle_ms": 0,
                },
            })
            self.assertIn("tier=target_not_found", bad_st["result"]["content"][0]["text"])

            # Safe non-mutating check for compact AX diff and wait_gone when element absent
            diff_act = self._rpc(proc, 7, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "actions": [{"type": "wait_gone", "query": "__CUA_AlreadyAbsent__", "ms": 200}],
                    "observe_after": True,
                    "ax_mode": "diff",
                    "image": "never",
                },
            })
            diff_text = diff_act["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", diff_text)
            self.assertIn("--- AX DIFF", diff_text)

            # Safe negative batch check: missing target fails cleanly and halts trailing step by default
            neg = self._rpc(proc, 8, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "actions": [
                        {"type": "click", "query": "__CUA_NoSuchElement_XYZ__"},
                        {"type": "wait_ms", "ms": 15},
                    ],
                    "observe_after": False,
                    "image": "never",
                    "settle_ms": 10,
                },
            })
            neg_text = neg["result"]["content"][0]["text"]
            self.assertIn("any_failed=true", neg_text)
            self.assertIn("tier=target_not_found", neg_text)
            self.assertIn("tier=skipped_after_failure", neg_text)

            # Optional missing target + optional wait_text timeout + overlay annotate must succeed without aborting batch
            opt_ann = self._rpc(proc, 801, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "actions": [
                        {"type": "click", "query": "__CUA_OptionalMissing__", "optional": True},
                        {"type": "wait_text", "query": "__CUA_OptionalAbsent__", "ms": 120, "optional": True},
                        {"type": "annotate", "x": 120, "y": 120, "label": "Regression check", "ms": 400},
                    ],
                    "observe_after": False,
                    "image": "never",
                },
            })
            opt_txt = opt_ann["result"]["content"][0]["text"]
            self.assertIn("any_failed=false", opt_txt, opt_txt)
            self.assertIn("tier=optional_not_found", opt_txt, opt_txt)
            self.assertIn("tier=optional_timeout", opt_txt, opt_txt)
            self.assertIn("tier=overlay_annotate", opt_txt, opt_txt)
            self.assertNotIn("skipped_after_failure", opt_txt, opt_txt)

            # Default inline cua_observe caps max_edge at 1024px when max_edge and save_path are omitted
            obs_def = self._rpc(proc, 802, "tools/call", {
                "name": "cua_observe",
                "arguments": {"window_id": wid, "image": True, "ax": False},
            })
            def_content = obs_def["result"]["content"]
            self.assertGreaterEqual(len(def_content), 2, def_content)
            with Image.open(io.BytesIO(base64.b64decode(def_content[1]["data"]))) as im_def:
                self.assertLessEqual(max(im_def.size), 1024)

            # Unknown key must fail immediately with tier=unknown_key without foreground assist
            bad_key = self._rpc(proc, 9, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "actions": [
                        {"type": "key", "value": "__NoSuchKey_XYZ__"},
                        {"type": "wait_ms", "ms": 15},
                    ],
                    "observe_after": False,
                    "image": "never",
                    "settle_ms": 10,
                },
            })
            bad_key_text = bad_key["result"]["content"][0]["text"]
            self.assertIn("any_failed=true", bad_key_text)
            self.assertIn("tier=unknown_key", bad_key_text)
            self.assertNotIn("tier=tier4_foreground", bad_key_text)
            self.assertIn("tier=skipped_after_failure", bad_key_text)

            # Drag with missing element selector must fail cleanly with target_not_found
            bad_drag = self._rpc(proc, 10, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "actions": [{"type": "drag", "from_query": "__MissingDragStart__", "to_x": 200, "to_y": 200}],
                    "observe_after": False,
                    "image": "never",
                    "settle_ms": 0,
                },
            })
            self.assertIn("tier=target_not_found", bad_drag["result"]["content"][0]["text"])

            # select_file with non-existent file must fail fast with file_not_found without touching UI
            bad_sf = self._rpc(proc, 11, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "actions": [{"type": "select_file", "path": "/tmp/__cua_no_such_file_99999__.png"}],
                    "observe_after": False,
                    "image": "never",
                    "settle_ms": 0,
                },
            })
            self.assertIn("tier=file_not_found", bad_sf["result"]["content"][0]["text"])

            # stroke with <2 points must fail fast with invalid_points without touching UI
            bad_stroke = self._rpc(proc, 12, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "actions": [{"type": "stroke", "points": [[100, 100]]}],
                    "observe_after": False,
                    "image": "never",
                    "settle_ms": 0,
                },
            })
            self.assertIn("tier=invalid_points", bad_stroke["result"]["content"][0]["text"])

            # Leading blank lines & spaces before JSON-RPC line must never crash Data slice indexing
            proc.stdin.write("\n  \n" + json.dumps({"jsonrpc": "2.0", "id": 13, "method": "ping"}) + "\n")
            proc.stdin.flush()
            ping_resp = json.loads(proc.stdout.readline())
            self.assertEqual(ping_resp["id"], 13)

            # Multi-agent cooperative window lease + protected cua_close_stream + concurrent JSON-RPC dispatch
            obs_lease = self._rpc(proc, 14, "tools/call", {
                "name": "cua_observe",
                "arguments": {"window_id": wid, "image": False, "ax": False, "agent_id": "test-agent-a"},
            })
            self.assertFalse(obs_lease["result"]["isError"])

            win_owned = self._rpc(proc, 15, "tools/call", {"name": "cua_windows", "arguments": {}})
            self.assertIn("owner=test-agent-a", win_owned["result"]["content"][0]["text"])

            # Different agent attempting to mutate leased window is blocked cleanly with zero OS input
            conflict = self._rpc(proc, 16, "tools/call", {
                "name": "cua_act",
                "arguments": {
                    "window_id": wid,
                    "agent_id": "test-agent-b",
                    "actions": [{"type": "key", "value": "escape"}],
                    "observe_after": False,
                    "image": "never",
                    "settle_ms": 0,
                },
            })
            conflict_text = conflict["result"]["content"][0]["text"]
            self.assertIn("tier=window_owned_by_other_agent", conflict_text)
            self.assertIn("WINDOW LEASE CONFLICT", conflict_text)

            # Untagged cua_close_stream without force must protect test-agent-a's active lease
            scoped_close = self._rpc(proc, 17, "tools/call", {
                "name": "cua_close_stream",
                "arguments": {},
            })
            scoped_text = scoped_close["result"]["content"][0]["text"]
            self.assertIn("window_id=SCOPED", scoped_text)
            self.assertIn(str(wid), scoped_text)

            # Concurrent JSON-RPC dispatch: fast cua_windows overtakes slow wait_ms cua_act on same MCP process
            proc.stdin.write(json.dumps({
                "jsonrpc": "2.0",
                "id": 18,
                "method": "tools/call",
                "params": {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "agent_id": "test-agent-a",
                        "actions": [{"type": "wait_ms", "ms": 380}],
                        "observe_after": False,
                        "image": "never",
                        "settle_ms": 0,
                    },
                },
            }) + "\n")
            proc.stdin.write(json.dumps({
                "jsonrpc": "2.0",
                "id": 19,
                "method": "tools/call",
                "params": {"name": "cua_windows", "arguments": {}},
            }) + "\n")
            proc.stdin.flush()
            first_conc = json.loads(proc.stdout.readline())
            second_conc = json.loads(proc.stdout.readline())
            self.assertEqual(first_conc["id"], 19, f"Expected fast cua_windows (19) before slow wait_ms (18), got {first_conc['id']}")
            self.assertEqual(second_conc["id"], 18)

            # Scoped release by agent_id cleans only test-agent-a's lease
            close_agent = self._rpc(proc, 20, "tools/call", {
                "name": "cua_close_stream",
                "arguments": {"agent_id": "test-agent-a"},
            })
            self.assertIn("closed agent_id=test-agent-a", close_agent["result"]["content"][0]["text"])
            self.assertIn(str(wid), close_agent["result"]["content"][0]["text"])

            close = self._rpc(proc, 21, "tools/call", {
                "name": "cua_close_stream",
                "arguments": {"window_id": wid},
            })
            self.assertIn(f"window_id={wid}", close["result"]["content"][0]["text"])

            print(
                f"\n[cua MCP] cold_observe={(t1 - t0) * 1000:.1f}ms, warm_observe={(t3 - t2) * 1000:.1f}ms"
            )
        finally:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
            rc = proc.wait(timeout=5)
            if proc.stdout:
                proc.stdout.close()
            if proc.stderr:
                proc.stderr.close()
            self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
