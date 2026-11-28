import base64
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path

from PIL import Image


WINDOWS_MCP_DIR = Path(__file__).resolve().parents[1] / "windows"
if str(WINDOWS_MCP_DIR) not in sys.path:
    sys.path.insert(0, str(WINDOWS_MCP_DIR))

import cua_windows_mcp as win_mcp  # noqa: E402
import win_coord  # noqa: E402
import win_input  # noqa: E402
import win_overlay  # noqa: E402


class FakeUIAWorker:
    def __init__(self, items=None, fail_act=False, fail_scroll=True):
        self.items = list(items or [])
        self.fail_act = fail_act
        self.fail_scroll = fail_scroll
        self.calls = []
        self.closed = False

    @staticmethod
    def is_supported():
        return True

    def extract(self, window_id, bounds, max_nodes=2400, freshly_enabled=False):
        self.calls.append(("extract", int(window_id)))
        return [dict(item) for item in self.items]

    def act(self, window_id, eid=None, runtime_id=None, kind="click", value=None, action=""):
        self.calls.append(("act", int(window_id), eid, kind, value, action))
        if self.fail_act:
            return (False, "uia_no_pattern")
        return (True, "tier1_uia_invoke" if kind != "set_value" else "tier1_uia_value")

    def scroll(self, window_id, bounds, abs_x, abs_y, dy_lines, dx_lines, eid=None):
        self.calls.append(("scroll", int(window_id), dy_lines, dx_lines, eid))
        if self.fail_scroll:
            return (False, "uia_scroll_miss")
        return (True, "tier1_uia_scroll_pattern")

    def clear(self, window_id=None):
        self.calls.append(("clear", window_id))

    def close(self):
        self.closed = True


def make_fake_cua_mod(fail_dispatch=False, img_size=(1600, 900), title="Demo Window"):
    mod = types.SimpleNamespace()
    mod.dispatched = []
    mod.micro_hops = []
    mod.launched = []
    mod.opened_urls = []
    mod.restored_fg = []
    mod.current_fg = 4242
    mod.cursor_pos = (100, 100)
    mod.title = title

    def list_windows():
        return [
            {
                "window_id": 4242,
                "pid": 900,
                "app": "DemoApp",
                "title": mod.title,
                "bounds": [0, 0, img_size[0], img_size[1]],
                "focused": mod.current_fg == 4242,
                "minimized": False,
            }
        ]

    def _capture_window_image(window_id):
        return Image.new("RGBA", img_size, (32, 64, 128, 255))

    def _extract_elements_safe(window_id, max_elements=180, include_chrome=True):
        return []

    def dispatch_window_action(window_id, action, cache_dir=None):
        if fail_dispatch:
            raise RuntimeError("simulated dispatch failure")
        mod.dispatched.append((int(window_id), dict(action)))
        return {"center": [action.get("x", 0), action.get("y", 0)]}

    def _windows_cursor_micro_hop(window_id, step, cache_dir=None):
        mod.micro_hops.append((int(window_id), dict(step)))
        return True

    def launch_app(app, preserve_focus=True):
        mod.launched.append((app, preserve_focus))
        return {}

    def open_browser_window(browser, url=None, isolated=False):
        mod.opened_urls.append((browser, url, isolated))
        return {"window_id": 7777}

    def get_foreground_window():
        return mod.current_fg

    def restore_foreground_window(hwnd):
        mod.restored_fg.append(int(hwnd))
        mod.current_fg = int(hwnd)

    def get_cursor_pos():
        return mod.cursor_pos

    mod.list_windows = list_windows
    mod._capture_window_image = _capture_window_image
    mod._extract_elements_safe = _extract_elements_safe
    mod.dispatch_window_action = dispatch_window_action
    mod._windows_cursor_micro_hop = _windows_cursor_micro_hop
    mod.launch_app = launch_app
    mod.open_browser_window = open_browser_window
    mod.get_foreground_window = get_foreground_window
    mod.restore_foreground_window = restore_foreground_window
    mod.get_cursor_pos = get_cursor_pos
    return mod


class CuaWindowsMcpTests(unittest.TestCase):
    def test_jsonrpc_newline_and_content_length_framing(self):
        server = win_mcp.CuaWindowsServer(cua_mod=make_fake_cua_mod(), uia_worker=FakeUIAWorker())
        requests = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "ping"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 4, "method": "unknown/method"},
        ]

        nl_in = io.BytesIO(b"".join((json.dumps(r) + "\n").encode("utf-8") for r in requests))
        nl_out = io.BytesIO()
        win_mcp.serve_stdio(server, nl_in, nl_out)
        nl_lines = [json.loads(line.decode("utf-8")) for line in nl_out.getvalue().splitlines() if line.strip()]
        self.assertEqual([m["id"] for m in nl_lines], [1, 2, 3, 4])
        self.assertEqual(nl_lines[0]["result"]["serverInfo"]["name"], "cua")
        self.assertEqual(nl_lines[0]["result"]["protocolVersion"], "2025-03-26")
        self.assertEqual([t["name"] for t in nl_lines[2]["result"]["tools"]], ["cua_windows", "cua_observe", "cua_act", "cua_close_stream"])
        self.assertEqual(nl_lines[3]["error"]["code"], -32601)

        cl_chunks = []
        for r in requests:
            body = json.dumps(r).encode("utf-8")
            cl_chunks.append(f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body)
        cl_in = io.BytesIO(b"".join(cl_chunks))
        cl_out = io.BytesIO()
        win_mcp.serve_stdio(server, cl_in, cl_out)
        raw = cl_out.getvalue()
        self.assertIn(b"Content-Length:", raw)
        parsed = []
        pos = 0
        while pos < len(raw):
            hdr_end = raw.index(b"\r\n\r\n", pos)
            hdr = raw[pos:hdr_end].decode("ascii")
            length = int(hdr.split(":", 1)[1].strip())
            body = raw[hdr_end + 4 : hdr_end + 4 + length]
            parsed.append(json.loads(body.decode("utf-8")))
            pos = hdr_end + 4 + length
        self.assertEqual([m["id"] for m in parsed], [1, 2, 3, 4])

    def test_schema_parity_with_contract(self):
        by_name = {tool["name"]: tool for tool in win_mcp.MCP_TOOLS_SCHEMA}
        self.assertEqual(list(by_name.keys()), ["cua_windows", "cua_observe", "cua_act", "cua_close_stream"])
        self.assertIn("new_window", by_name["cua_windows"]["inputSchema"]["properties"])
        self.assertEqual(set(by_name["cua_observe"]["inputSchema"]["required"]), {"window_id"})
        self.assertIn("save_path", by_name["cua_observe"]["inputSchema"]["properties"])
        self.assertIn("crop", by_name["cua_observe"]["inputSchema"]["properties"])
        self.assertEqual(set(by_name["cua_act"]["inputSchema"]["required"]), {"window_id", "actions"})
        self.assertIn("collage_path", by_name["cua_act"]["inputSchema"]["properties"])
        self.assertIn("stop_on_error", by_name["cua_act"]["inputSchema"]["properties"])
        self.assertIn("ax_mode", by_name["cua_act"]["inputSchema"]["properties"])
        self.assertEqual(by_name["cua_act"]["inputSchema"]["properties"]["ax_mode"]["enum"], ["auto", "diff", "full"])
        self.assertEqual(by_name["cua_act"]["inputSchema"]["properties"]["image"]["enum"], ["auto", "always", "never"])
        for tool_name in ("cua_windows", "cua_observe", "cua_act", "cua_close_stream"):
            self.assertIn("agent_id", by_name[tool_name]["inputSchema"]["properties"])
        self.assertIn("force", by_name["cua_close_stream"]["inputSchema"]["properties"])

    def test_cua_windows_and_observe_inline_jpeg(self):
        items = [
            {"id": "e1", "role": "TabItem", "label": "Docs", "value": "", "bounds": [16, 0, 160, 32], "selected": True, "is_tab": True, "runtime_id": "42.0"},
            {"id": "e2", "role": "Button", "label": "Save", "value": "", "bounds": [16, 32, 160, 48], "runtime_id": "42.1"},
            {"id": "e3", "role": "Edit", "label": "Title", "value": "Draft", "bounds": [16, 96, 320, 48], "runtime_id": "42.2"},
            {"id": "e4", "role": "Button", "label": "Cancel", "value": "", "bounds": [192, 32, 160, 48], "enabled": False, "runtime_id": "42.3"},
        ]
        cua_mod = make_fake_cua_mod(img_size=(1600, 900))
        server = win_mcp.CuaWindowsServer(cua_mod=cua_mod, uia_worker=FakeUIAWorker(items))

        win_res = server.handle_tool_call("cua_windows", {})
        self.assertFalse(win_res["isError"])
        self.assertIn("wid=4242", win_res["content"][0]["text"])
        self.assertIn("FOCUSED", win_res["content"][0]["text"])

        nw_res = server.handle_tool_call("cua_windows", {"open_url": "https://example.com", "new_window": True})
        self.assertFalse(nw_res["isError"])
        self.assertIn("new_window_id=7777", nw_res["content"][0]["text"])

        orig_open_browser = cua_mod.open_browser_window
        cua_mod.open_browser_window = lambda browser, url=None, isolated=False: {"window": {"window_id": 8888}}
        try:
            nw_nested = server.handle_tool_call("cua_windows", {"open_url": "https://example.org", "new_window": True})
            self.assertFalse(nw_nested["isError"])
            self.assertIn("new_window_id=8888", nw_nested["content"][0]["text"])
        finally:
            cua_mod.open_browser_window = orig_open_browser

        obs = server.handle_tool_call("cua_observe", {"window_id": 4242, "image": True, "max_edge": 1000})
        self.assertFalse(obs["isError"])
        self.assertEqual(len(obs["content"]), 2)
        obs_text = obs["content"][0]["text"]
        self.assertIn("coord_space=1000x562", obs_text)
        self.assertIn('e1 tab "Docs" @60,10 sel', obs_text)
        self.assertIn('e2 button "Save" @60,35', obs_text)
        self.assertIn('e3 input "Title" val="Draft"', obs_text)
        self.assertIn('e4 button "Cancel" @170,35 dis', obs_text)
        img_block = obs["content"][1]
        self.assertEqual(img_block["type"], "image")
        self.assertEqual(img_block["mimeType"], "image/jpeg")
        with Image.open(io.BytesIO(base64.b64decode(img_block["data"]))) as decoded:
            self.assertEqual(decoded.size, (1000, 562))

        act = server.handle_tool_call(
            "cua_act", {"window_id": 4242, "actions": [{"type": "click", "x": 500, "y": 281}], "image": "never", "settle_ms": 0}
        )
        self.assertIn('title="Demo Window"', act["content"][0]["text"])
        self.assertEqual(cua_mod.dispatched[-1][1]["x"], 800)
        self.assertEqual(cua_mod.dispatched[-1][1]["y"], 450)

        with tempfile.TemporaryDirectory() as tmpdir:
            out_png = Path(tmpdir) / "cropped.png"
            obs_crop = server.handle_tool_call(
                "cua_observe",
                {"window_id": 4242, "image": False, "max_edge": 1000, "crop": [10, 20, 240, 120], "save_path": str(out_png)},
            )
            self.assertIn(f"saved={out_png.resolve()}", obs_crop["content"][0]["text"])
            self.assertTrue(out_png.is_file())
            with Image.open(out_png) as cropped_im:
                self.assertEqual(cropped_im.size, (240, 120))

    def test_ranked_lookup_role_guard_and_cache_freshness(self):
        items = [
            {"id": "e1", "role": "TabItem", "label": "Inbox", "value": "", "bounds": [0, 0, 100, 24], "is_tab": True},
            {"id": "e2", "role": "Text", "label": "Save", "value": "", "bounds": [10, 40, 60, 20]},
            {"id": "e3", "role": "Button", "label": "Save Draft", "value": "", "bounds": [10, 70, 90, 28]},
            {"id": "e4", "role": "Button", "label": "Save", "value": "", "bounds": [110, 70, 80, 28]},
        ]
        worker = FakeUIAWorker(items)
        server = win_mcp.CuaWindowsServer(cua_mod=make_fake_cua_mod(), uia_worker=worker)

        server.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})
        self.assertEqual(sum(1 for c in worker.calls if c[0] == "extract"), 1)

        # Missing query with role MUST return None instead of falling back to the first element of that role
        self.assertIsNone(server.cache.lookup(4242, query="Nonexistent Tab", role="tab"))
        # Exact interactive button beats both Text "Save" and prefix "Save Draft"
        picked = server.cache.lookup(4242, query="Save")
        self.assertIsNotNone(picked)
        self.assertEqual(picked["id"], "e4")

        # Fresh cache from cua_observe is reused by cua_act without an extra pre-batch walk
        res = server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"click": "e4"}], "observe_after": False, "image": "never", "settle_ms": 0},
        )
        self.assertIn("tier1_uia_invoke", res["content"][0]["text"])
        self.assertEqual(sum(1 for c in worker.calls if c[0] == "extract"), 1)

    def test_hover_modifiers_already_selected_scroll_drag_and_focus_guard(self):
        items = [
            {"id": "e1", "role": "TabItem", "label": "Active Tab", "value": "", "bounds": [10, 0, 120, 24], "selected": True, "is_tab": True},
            {"id": "e2", "role": "Button", "label": "Open Link", "value": "", "bounds": [20, 50, 100, 30]},
            {"id": "e3", "role": "Edit", "label": "Search", "value": "", "bounds": [20, 100, 200, 30]},
            {"id": "e4", "role": "Button", "label": "Drop Zone", "value": "", "bounds": [300, 200, 120, 40]},
        ]
        worker = FakeUIAWorker(items)
        cua_mod = make_fake_cua_mod()
        server = win_mcp.CuaWindowsServer(cua_mod=cua_mod, uia_worker=worker)
        server.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})

        # Hover succeeds instead of unsupported action; already-selected tab skips re-clicking
        res_ha = server.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [
                    {"type": "hover", "id": "e2"},
                    {"type": "click", "id": "e1"},
                ],
                "observe_after": False,
                "image": "never",
                "settle_ms": 0,
            },
        )
        txt = res_ha["content"][0]["text"]
        self.assertIn("any_failed=False", txt)
        self.assertIn("tier=tier3_win32_hover", txt)
        self.assertIn("tier=already_selected", txt)
        self.assertEqual(cua_mod.dispatched[0][1]["type"], "move")

        # Line-based scroll delta converts to Win32 WHEEL_DELTA units and handles direction + horizontal dx
        self.assertEqual(win_input.lines_to_wheel_delta(-5), -300)
        self.assertEqual(win_input.lines_to_wheel_delta(-1), -120)
        self.assertEqual(win_input.lines_to_wheel_delta(-120), -120)
        self.assertTrue(win_input.text_value_matches("https://www.example.com/", "example.com"))

        res_sc = server.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [
                    {"type": "scroll", "direction": "down", "amount": 2},
                    {"type": "drag", "from_id": "e2", "to_id": "e4"},
                ],
                "observe_after": False,
                "image": "never",
                "settle_ms": 0,
            },
        )
        self.assertIn("any_failed=False", res_sc["content"][0]["text"])
        scroll_call = next(a for _, a in cua_mod.dispatched if a["type"] == "scroll")
        self.assertEqual(scroll_call["delta"], -240)
        drag_call = next(a for _, a in cua_mod.dispatched if a["type"] == "drag")
        self.assertEqual((drag_call["from_x"], drag_call["from_y"]), (70, 65))
        self.assertEqual((drag_call["to_x"], drag_call["to_y"]), (360, 220))

        # Drag missing selector fails cleanly with target_not_found
        res_bad_drag = server.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [{"type": "drag", "from_query": "__Missing__", "to_id": "e4"}],
                "observe_after": False,
                "image": "never",
                "settle_ms": 0,
            },
        )
        self.assertIn("tier=target_not_found", res_bad_drag["content"][0]["text"])

        # Submit after Tier 1 UIA value targets the input coordinates, not window corner (10, 10)
        server.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [{"type": "type", "id": "e3", "value": "hello", "submit": True}],
                "observe_after": False,
                "image": "never",
                "settle_ms": 0,
            },
        )
        key_call = next(a for _, a in reversed(cua_mod.dispatched) if a["type"] == "key")
        self.assertEqual((key_call["x"], key_call["y"]), (120, 115))

        # FocusStealPreventer restores prior HWND if stolen while cursor is idle, and yields if cursor moved
        guard = win_input.FocusStealPreventer()
        cua_mod.current_fg = 9999
        cua_mod.cursor_pos = (100, 100)
        prev_fg, start_pos = guard.capture_before(4242, cua_mod)
        cua_mod.current_fg = 4242
        guard.restore_if_stolen(prev_fg, start_pos, 4242, 900, cua_mod, schedule_trailing=False)
        self.assertEqual(cua_mod.current_fg, 9999)

        cua_mod.current_fg = 4242
        cua_mod.cursor_pos = (150, 100)  # user moved cursor > 10px -> yield
        guard.restore_if_stolen(prev_fg, start_pos, 4242, 900, cua_mod, schedule_trailing=False)
        self.assertEqual(cua_mod.current_fg, 4242)

        # URL validation rejects control characters and non-http schemes
        with self.assertRaises(ValueError):
            win_input.open_url_background(cua_mod, "javascript:alert(1)")
        with self.assertRaises(ValueError):
            win_input.open_url_background(cua_mod, "https://example.com\n--evil")

        # Virtual cursor overlay premultiplied BGRA frame rendering & disable behavior
        base_frame = win_overlay.render_cursor_frame_bgra(None)
        ripple_frame = win_overlay.render_cursor_frame_bgra(0.35)
        self.assertEqual(len(base_frame), win_overlay.CANVAS_SIZE * win_overlay.CANVAS_SIZE * 4)
        self.assertNotEqual(base_frame, ripple_frame)
        disabled_ov = win_overlay.WinVirtualCursorOverlay(enabled=False)
        disabled_ov.move_and_pulse(100, 100, click=True)
        disabled_ov.hide_now()
        disabled_ov.close()

    def test_cua_act_tiers_shorthand_and_auto_image(self):
        items = [
            {"id": "e1", "role": "Button", "label": "Save", "value": "", "bounds": [10, 20, 80, 30], "runtime_id": "42.1"},
            {"id": "e2", "role": "Edit", "label": "Name", "value": "", "bounds": [10, 60, 200, 30], "runtime_id": "42.2"},
            {"id": "e3", "role": "Button", "label": "Close", "value": "", "bounds": [100, 20, 80, 30], "runtime_id": "42.3"},
        ]
        worker = FakeUIAWorker(items)
        cua_mod = make_fake_cua_mod()
        server = win_mcp.CuaWindowsServer(cua_mod=cua_mod, uia_worker=worker)

        res_ok = server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"click": "e1"}, {"type": "wait_ms", "ms": 15}], "image": "auto", "settle_ms": 0},
        )
        self.assertFalse(res_ok["isError"])
        self.assertEqual(len(res_ok["content"]), 1)
        self.assertIn("tier1_uia_invoke", res_ok["content"][0]["text"])
        self.assertIn("image=omitted", res_ok["content"][0]["text"])

        worker.fail_act = True
        res_fallback = server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "click", "id": "e1"}], "allow_activate": False, "image": "auto", "settle_ms": 0},
        )
        self.assertEqual(len(cua_mod.dispatched), 1)
        self.assertEqual(cua_mod.dispatched[0][1]["x"], 50)
        self.assertIn("tier3_win32_msg", res_fallback["content"][0]["text"])

        # Normal accessible UI (>= 3 elements) must NOT escalate Tier 3 clicks to physical cursor micro-hop
        res_accessible_no_hop = server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "click", "id": "e1"}], "image": "auto", "settle_ms": 0},
        )
        self.assertIn("tier3_win32_msg", res_accessible_no_hop["content"][0]["text"])
        self.assertEqual(len(cua_mod.micro_hops), 0)

        # Visual canvas (< 3 elements) escalates unchanged Tier 3 click to micro-hop when allow_activate=True
        canvas_srv = win_mcp.CuaWindowsServer(cua_mod=cua_mod, uia_worker=FakeUIAWorker([]))
        res_tier4 = canvas_srv.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "click", "x": 100, "y": 100}], "image": "auto", "settle_ms": 0},
        )
        self.assertIn("tier4_micro_hop", res_tier4["content"][0]["text"])
        self.assertEqual(len(cua_mod.micro_hops), 1)

        cua_bad = make_fake_cua_mod(fail_dispatch=True)
        srv_fail = win_mcp.CuaWindowsServer(cua_mod=cua_bad, uia_worker=FakeUIAWorker(items, fail_act=True))
        res_fail = srv_fail.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "click", "id": "e1"}], "allow_activate": False, "image": "auto", "settle_ms": 0},
        )
        self.assertIn("any_failed=True", res_fail["content"][0]["text"])
        self.assertEqual(len(res_fail["content"]), 2)
        self.assertEqual(res_fail["content"][1]["type"], "image")

        res_missing = srv_fail.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [{"type": "click", "query": "__MissingButton__"}, {"type": "wait_ms", "ms": 15}],
                "observe_after": False,
                "image": "never",
                "settle_ms": 0,
            },
        )
        missing_text = res_missing["content"][0]["text"]
        self.assertIn("any_failed=True", missing_text)
        self.assertIn("tier=target_not_found", missing_text)
        self.assertIn("tier=skipped_after_failure", missing_text)

        # wait_gone & compact AX diff when title and entries stay stable
        srv_ok = win_mcp.CuaWindowsServer(cua_mod=cua_mod, uia_worker=FakeUIAWorker(items))
        srv_ok.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})
        res_diff = srv_ok.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [{"type": "wait_gone", "query": "__NotPresent__", "ms": 150}],
                "observe_after": True,
                "ax_mode": "auto",
                "image": "never",
            },
        )
        diff_text = res_diff["content"][0]["text"]
        self.assertIn("any_failed=False", diff_text)
        self.assertIn("--- AX DIFF", diff_text)

        # Wait alias coverage (text + timeout_ms) and empty-query missing_query fast failure
        res_wait_text = srv_ok.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [
                    {"type": "wait_text", "text": "Save", "timeout_ms": 150},
                    {"type": "wait_gone", "text": "__NotPresent__", "timeout_ms": 150},
                ],
                "observe_after": True,
                "image": "never",
            },
        )
        self.assertIn("any_failed=False", res_wait_text["content"][0]["text"])

        t_missing0 = time.perf_counter()
        res_missing_q = srv_ok.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [{"type": "wait_text", "text": "   ", "timeout_ms": 2000}],
                "observe_after": False,
                "image": "never",
            },
        )
        t_missing_ms = (time.perf_counter() - t_missing0) * 1000.0
        missing_txt = res_missing_q["content"][0]["text"]
        self.assertIn("any_failed=True", missing_txt)
        self.assertIn("tier=missing_query", missing_txt)
        self.assertLess(t_missing_ms, 200.0)

        # image="auto" omits image on text-lookup target_not_found when >= 3 elements exist
        res_lookup_miss = srv_ok.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [{"type": "click", "query": "__MissingControl__"}],
                "observe_after": True,
                "image": "auto",
            },
        )
        self.assertEqual(len(res_lookup_miss["content"]), 1)
        self.assertIn("image=omitted", res_lookup_miss["content"][0]["text"])

        # Compound select action: missing_option, happy path with dynamic option, and option_not_found
        combo_items = [
            {"id": "e1", "role": "ComboBox", "label": "Category", "value": "Art", "bounds": [10, 20, 140, 28], "runtime_id": "42.1"},
            {"id": "e2", "role": "MenuItem", "label": "Programming", "value": "", "bounds": [10, 52, 140, 24], "runtime_id": "42.2"},
            {"id": "e3", "role": "Button", "label": "Done", "value": "", "bounds": [10, 90, 80, 24], "runtime_id": "42.3"},
        ]
        srv_sel = win_mcp.CuaWindowsServer(cua_mod=cua_mod, uia_worker=FakeUIAWorker(combo_items))
        srv_sel.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})
        res_sel_miss_opt = srv_sel.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "select", "id": "e1", "option": "   "}], "observe_after": False, "image": "never"},
        )
        self.assertIn("tier=missing_option", res_sel_miss_opt["content"][0]["text"])

        res_sel_ok = srv_sel.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "select", "id": "e1", "option": "Programming"}], "observe_after": True, "image": "auto"},
        )
        self.assertIn("any_failed=False", res_sel_ok["content"][0]["text"])
        self.assertIn("tier=tier1_uia_select", res_sel_ok["content"][0]["text"])

        res_sel_not_found = srv_sel.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "select", "id": "e1", "option": "__NoSuchOption__", "timeout_ms": 120}], "observe_after": True, "image": "auto"},
        )
        self.assertIn("tier=option_not_found", res_sel_not_found["content"][0]["text"])

        # Native batched capture + collage_path in one turn (with observe_after=False & settle_ms)
        with tempfile.TemporaryDirectory() as tmpdir_col:
            col_png = Path(tmpdir_col) / "col_2x2.png"
            t_col0 = time.perf_counter()
            res_col = srv_fail.handle_tool_call(
                "cua_act",
                {
                    "window_id": 4242,
                    "actions": [
                        {"type": "capture", "crop": [0, 0, 400, 225], "label": "20%"},
                        {"type": "capture", "crop": [0, 0, 400, 225], "label": "40%"},
                        {"type": "capture", "crop": [0, 0, 400, 225], "label": "60%"},
                        {"type": "capture", "crop": [0, 0, 400, 225], "label": "80%"},
                    ],
                    "observe_after": False,
                    "collage_path": str(col_png),
                    "image": "never",
                    "settle_ms": 60,
                },
            )
            t_col_ms = (time.perf_counter() - t_col0) * 1000.0
            self.assertGreaterEqual(t_col_ms, 50.0)
            self.assertIn(f"collage_saved={col_png.resolve()}", res_col["content"][0]["text"])
            self.assertTrue(col_png.is_file())
            with Image.open(col_png) as cim:
                self.assertLessEqual(cim.width, 1536)
                self.assertGreater(cim.width, 400)

        close_all = srv_fail.handle_tool_call("cua_close_stream", {})
        self.assertIn("window_id=ALL", close_all["content"][0]["text"])
        self.assertTrue(srv_fail.uia.closed)

    def test_honest_text_matching_tab_guard_stable_ids_and_error_isolation(self):
        # Honest text verification matches macOS contract (rejects stale concatenation & non-empty clear, normalizes CRLF)
        promo = "Dozens of calm offline games for toddlers ages 2-5 with 7 free forever and zero ads."
        self.assertTrue(win_input.text_value_matches(promo, promo))
        self.assertFalse(win_input.text_value_matches("OLD STALE " + promo, promo, appended=False))
        self.assertTrue(win_input.text_value_matches("OLD STALE " + promo, promo, appended=True))
        self.assertTrue(win_input.text_value_matches("Line 1\r\n\r\nLine 2", "Line 1\n\nLine 2"))
        self.assertFalse(win_input.text_value_matches("still here", "", appended=False))
        self.assertTrue(win_input.text_value_matches("   ", "", appended=False))

        # DPI-scaled overlay rendering
        scaled_frame = win_overlay.render_cursor_frame_bgra(None, canvas_size=144)
        self.assertEqual(len(scaled_frame), 144 * 144 * 4)

        # FocusStealPreventer yields when keyboard/HID input is recent even if mouse didn't move
        guard = win_input.FocusStealPreventer()
        cua_mod = make_fake_cua_mod()
        cua_mod.current_fg = 9999
        cua_mod.cursor_pos = (100, 100)
        cua_mod.get_idle_ms = lambda: 80
        prev_fg, start_pos = guard.capture_before(4242, cua_mod)
        cua_mod.current_fg = 4242
        guard.restore_if_stolen(prev_fg, start_pos, 4242, 900, cua_mod, schedule_trailing=False)
        self.assertEqual(cua_mod.current_fg, 4242)

        # Browser Tab-Guard halts mutating actions when user switches to another tab
        cua_browser = make_fake_cua_mod(title="Docs - Chrome")
        orig_list = cua_browser.list_windows
        cua_browser.list_windows = lambda: [{**w, "app": "chrome"} for w in orig_list()]
        tabs_items = [
            {"id": "e1", "role": "TabItem", "label": "Docs", "value": "", "bounds": [0, 0, 100, 28], "selected": True, "is_tab": True, "runtime_id": "1.1"},
            {"id": "e2", "role": "TabItem", "label": "YouTube", "value": "", "bounds": [104, 0, 100, 28], "selected": False, "is_tab": True, "runtime_id": "1.2"},
            {"id": "e3", "role": "Button", "label": "Submit", "value": "", "bounds": [40, 120, 100, 32], "runtime_id": "1.3"},
        ]
        srv_b = win_mcp.CuaWindowsServer(cua_mod=cua_browser, uia_worker=FakeUIAWorker(tabs_items))
        srv_b.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})
        cua_browser.title = "YouTube - Chrome"
        res_tg = srv_b.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "click", "id": "e3"}], "image": "auto", "settle_ms": 0},
        )
        tg_txt = res_tg["content"][0]["text"]
        self.assertIn("tier=user_switched_tab", tg_txt)
        self.assertIn("--- TAB GUARD ---", tg_txt)
        self.assertIn("image=omitted", tg_txt)
        self.assertEqual(len(cua_browser.dispatched), 0)

        # Coordinate-less type must NOT click (10, 10)
        cua_type = make_fake_cua_mod()
        srv_t = win_mcp.CuaWindowsServer(cua_mod=cua_type, uia_worker=FakeUIAWorker(tabs_items, fail_act=True))
        srv_t.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})
        srv_t.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "type", "value": "https://example.com"}], "observe_after": False, "image": "never", "settle_ms": 0},
        )
        self.assertEqual(len(cua_type.dispatched), 1)
        self.assertNotIn("x", cua_type.dispatched[0][1])
        self.assertNotIn("y", cua_type.dispatched[0][1])

        # Stable element IDs keep diff compact when an extra banner/modal appears on the same page
        worker_dyn = FakeUIAWorker([
            {"id": "e1", "role": "Button", "label": "Save", "value": "", "bounds": [20, 40, 80, 30], "runtime_id": "10.1"},
            {"id": "e2", "role": "Button", "label": "Cancel", "value": "", "bounds": [120, 40, 80, 30], "runtime_id": "10.2"},
            {"id": "e3", "role": "Edit", "label": "Name", "value": "A", "bounds": [20, 90, 200, 30], "runtime_id": "10.3"},
        ])
        srv_dyn = win_mcp.CuaWindowsServer(cua_mod=make_fake_cua_mod(), uia_worker=worker_dyn)
        srv_dyn.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})
        # Insert a toast at index 0 — existing items keep e1/e2/e3 and toast gets e4!
        worker_dyn.items.insert(0, {"id": "e1", "role": "Text", "label": "Saved!", "value": "", "bounds": [20, 4, 120, 20], "runtime_id": "10.99"})
        res_dyn = srv_dyn.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "wait_ms", "ms": 10}], "ax_mode": "auto", "image": "never", "settle_ms": 0},
        )
        dyn_txt = res_dyn["content"][0]["text"]
        self.assertIn("--- AX DIFF", dyn_txt)
        self.assertIn('+ e4 text "Saved!"', dyn_txt)
        self.assertIn("unchanged=3", dyn_txt)

        # Post-wait_text ax_fresh avoids a duplicate UIA walk when settle_ms=0
        worker_wait = FakeUIAWorker(tabs_items)
        srv_w = win_mcp.CuaWindowsServer(cua_mod=make_fake_cua_mod(), uia_worker=worker_wait)
        srv_w.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})
        before_walks = sum(1 for c in worker_wait.calls if c[0] == "extract")
        srv_w.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "wait_text", "query": "Submit", "ms": 150}], "observe_after": True, "image": "never"},
        )
        after_walks = sum(1 for c in worker_wait.calls if c[0] == "extract")
        self.assertEqual(after_walks - before_walks, 1)

        # Uncaught tool exception in JSON-RPC stdio must return isError=True without crashing the server,
        # and Content-Type before Content-Length must parse cleanly
        bad_req = json.dumps({"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": {"name": "cua_windows", "arguments": {"open_url": "javascript:alert(1)"}}}).encode("utf-8")
        ok_req = json.dumps({"jsonrpc": "2.0", "id": 11, "method": "ping"}).encode("utf-8")
        stream_in = io.BytesIO(
            f"Content-Type: application/json\r\nContent-Length: {len(bad_req)}\r\n\r\n".encode("ascii")
            + bad_req
            + f"Content-Length: {len(ok_req)}\r\n\r\n".encode("ascii")
            + ok_req
        )
        stream_out = io.BytesIO()
        win_mcp.serve_stdio(win_mcp.CuaWindowsServer(cua_mod=make_fake_cua_mod(), uia_worker=FakeUIAWorker()), stream_in, stream_out)
        raw_out = stream_out.getvalue()
        self.assertIn(b'"id":10', raw_out)
        self.assertIn(b'"isError":true', raw_out)
        self.assertIn(b'"id":11', raw_out)

        # Key parser accepts win+, ctrl++, Page_Down, and rejects unknown keys cleanly
        cua_real = win_mcp.load_window_cua()
        self.assertEqual(cua_real._parse_key_chord("win+r"), (["cmd"], "r"))
        self.assertEqual(cua_real._parse_key_chord("ctrl++"), (["ctrl"], "+"))
        self.assertEqual(cua_real._resolve_windows_vk(object(), "Page_Down"), (0x22, []))
        self.assertEqual(cua_real._resolve_windows_vk(object(), "+"), (0xBB, ["shift"]))
        srv_key = win_mcp.CuaWindowsServer(cua_mod=cua_real, uia_worker=FakeUIAWorker(tabs_items))
        res_badk = srv_key.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "key", "value": "__NoSuchKey__"}], "observe_after": False, "image": "never", "settle_ms": 0},
        )
        # On macOS (non-Windows), list_windows won't contain 4242; validate helper directly as well
        if not res_badk.get("isError"):
            self.assertIn("tier=unknown_key", res_badk["content"][0]["text"])
        import win_batch

        ok_k, det_k = win_batch._validate_windows_key_spec(cua_real, "__NoSuchKey__")
        self.assertFalse(ok_k)
        self.assertIn("__NoSuchKey__", det_k)
        self.assertTrue(win_batch._validate_windows_key_spec(cua_real, "win+r")[0])
        self.assertTrue(win_batch._validate_windows_key_spec(cua_real, "ctrl++")[0])
        self.assertTrue(win_batch._validate_windows_key_spec(cua_real, "Page_Down")[0])

    def test_subprocess_mcp_clean_eof(self):
        script = WINDOWS_MCP_DIR / "cua_windows_mcp.py"
        proc = subprocess.Popen(
            [sys.executable, str(script), "--mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env={**os.environ, "CUA_DISABLE_OVERLAY": "1"},
        )
        try:
            proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}) + "\n")
            proc.stdin.flush()
            init = json.loads(proc.stdout.readline())
            self.assertEqual(init["result"]["serverInfo"]["name"], "cua")

            proc.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}) + "\n")
            proc.stdin.flush()
            tools = json.loads(proc.stdout.readline())
            self.assertEqual(len(tools["result"]["tools"]), 4)
        finally:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
            rc = proc.wait(timeout=5)
            if proc.stdout:
                proc.stdout.close()
            if proc.stderr:
                proc.stderr.close()
            self.assertEqual(rc, 0)

    def test_visual_change_detection_on_empty_ax_diff(self):
        from PIL import ImageDraw

        fake_cua = make_fake_cua_mod()
        show_popover = [False]

        def _render_ui(wid):
            img = Image.new("RGBA", (1280, 720), (245, 247, 250, 255))
            draw = ImageDraw.Draw(img)
            draw.rectangle([80, 90, 320, 140], fill=(32, 92, 210, 255), outline=(18, 52, 130, 255), width=2)
            draw.text((110, 108), "Actions", fill=(255, 255, 255, 255))
            draw.rectangle([80, 180, 960, 560], fill=(255, 255, 255, 255), outline=(205, 212, 224, 255), width=2)
            if show_popover[0]:
                draw.rectangle([100, 145, 360, 310], fill=(28, 34, 46, 255), outline=(0, 190, 240, 255), width=2)
                draw.text((120, 175), "Export CSV", fill=(245, 248, 252, 255))
            return img

        fake_cua._capture_window_image = _render_ui
        items = [
            {"role": "Button", "label": "Actions", "value": "", "bounds": [100, 100, 120, 32], "enabled": True, "selected": False, "in_web_content": True, "is_tab": False},
            {"role": "Button", "label": "Filter", "value": "", "bounds": [240, 100, 100, 32], "enabled": True, "selected": False, "in_web_content": True, "is_tab": False},
            {"role": "Text", "label": "Campaigns", "value": "", "bounds": [40, 40, 140, 24], "enabled": True, "selected": False, "in_web_content": True, "is_tab": False},
        ]
        server = win_mcp.CuaWindowsServer(cua_mod=fake_cua, uia_worker=FakeUIAWorker(items=items))

        # Initial observe records baseline 64x64 pre-JPEG visual digest
        obs = server.handle_tool_call("cua_observe", {"window_id": 4242, "image": True})
        self.assertEqual(len(obs["content"]), 2)

        # Click producing empty AX diff AND identical patterned RGBA UI must keep image omitted (no raw-vs-JPEG false positive)
        act_same = server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "click", "id": "e1"}], "image": "auto", "settle_ms": 0},
        )
        self.assertEqual(len(act_same["content"]), 1)
        self.assertIn("image=omitted", act_same["content"][0]["text"])
        self.assertNotIn("visual_changed=true", act_same["content"][0]["text"])

        # Click producing empty AX diff while pixels actually changed (unexposed popover) must attach JPEG + visual_changed=true
        show_popover[0] = True
        act_changed = server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "click", "id": "e1"}], "image": "auto", "settle_ms": 0},
        )
        self.assertEqual(len(act_changed["content"]), 2)
        self.assertEqual(act_changed["content"][1]["type"], "image")
        self.assertIn("visual_changed=true", act_changed["content"][0]["text"])
        self.assertIn("(no AX changes)", act_changed["content"][0]["text"])

        # Repeating click with popover still open (pixels now identical to updated baseline) must omit image again
        act_still = server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "click", "id": "e1"}], "image": "auto", "settle_ms": 0},
        )
        self.assertEqual(len(act_still["content"]), 1)
        self.assertIn("image=omitted", act_still["content"][0]["text"])
        self.assertNotIn("visual_changed=true", act_still["content"][0]["text"])

    def test_select_file_flat_crash_warning_and_spa_id_reset(self):
        fake_cua = make_fake_cua_mod()
        selected_files = []
        fake_cua.select_file_in_dialog = lambda wid, path: selected_files.append((int(wid), str(path)))
        # Flat gray image with thin scrollbar border -> crashed/blank renderer frame
        flat_im = Image.new("RGB", (640, 400), (118, 118, 118))
        for y in range(400):
            flat_im.putpixel((639, y), (20, 20, 20))
        fake_cua._capture_window_image = lambda wid: flat_im
        server = win_mcp.CuaWindowsServer(cua_mod=fake_cua, uia_worker=FakeUIAWorker(items=[]))

        obs_flat = server.handle_tool_call("cua_observe", {"window_id": 4242, "image": True})
        self.assertIn("renderer_crashed_or_blank=true", obs_flat["content"][0]["text"])
        self.assertIn("--- RENDERER WARNING ---", obs_flat["content"][0]["text"])

        # select_file with missing path fails fast without touching dialog
        bad_sf = server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "select_file", "path": "/tmp/__no_such_cua_file__.png"}], "observe_after": False, "settle_ms": 0},
        )
        self.assertIn("tier=file_not_found", bad_sf["content"][0]["text"])
        self.assertEqual(selected_files, [])

        # select_file with existing file delegates cleanly to select_file_in_dialog
        with tempfile.TemporaryDirectory() as td:
            f = Path(td) / "cover.png"
            f.write_bytes(b"PNG")
            ok_sf = server.handle_tool_call(
                "cua_act",
                {"window_id": 4242, "actions": [{"type": "select_file", "path": str(f)}], "observe_after": False, "settle_ms": 0},
            )
            self.assertIn("tier=tier1_select_file", ok_sf["content"][0]["text"])
            self.assertEqual(len(selected_files), 1)
            self.assertEqual(selected_files[0][1], str(f.resolve()))

        # ElementCache resets IDs back to e1..eN on SPA screen turnover (<20% non-tab overlap)
        tab = {"role": "TabItem", "label": "Amazon", "value": "", "bounds": [10, 10, 80, 24], "enabled": True, "selected": True, "in_web_content": False, "is_tab": True}
        old_page = [tab] + [
            {"role": "Button", "label": f"Old{i}", "value": "", "bounds": [100 * i, 100, 80, 30], "enabled": True, "selected": False, "in_web_content": True, "is_tab": False}
            for i in range(1, 5)
        ]
        server.cache.set_entries(4242, old_page, preserve_ids=False)
        small_edit = old_page[:-1] + [
            {"role": "Button", "label": "Added", "value": "", "bounds": [500, 100, 80, 30], "enabled": True, "selected": False, "in_web_content": True, "is_tab": False}
        ]
        kept = server.cache.set_entries(4242, small_edit, preserve_ids=True)
        self.assertEqual(next(e["id"] for e in kept if e["label"] == "Old2"), "e3")
        new_page = [tab] + [
            {"role": "Button", "label": f"New{i}", "value": "", "bounds": [100 * i, 100, 80, 30], "enabled": True, "selected": False, "in_web_content": True, "is_tab": False}
            for i in range(1, 5)
        ]
        reset = server.cache.set_entries(4242, new_page, preserve_ids=True)
        self.assertEqual([e["id"] for e in reset], ["e1", "e2", "e3", "e4", "e5"])

    def test_multipoint_stroke_canvas_auto_image_key_hold_and_shift_enter(self):
        import win_sendinput

        # Multi-point stroke sampler distributes evenly and enforces bounded total steps
        poly = win_sendinput.build_stroke_samples([(0, 0), (100, 0), (100, 100)], steps_per_segment=4)
        self.assertEqual(len(poly), 8)
        self.assertEqual(poly[0], (25, 0))
        self.assertEqual(poly[3], (100, 0))
        self.assertEqual(poly[-1], (100, 100))

        # Paint-like app with >3 toolbar controls still attaches inline screenshot after coordinate stroke
        toolbar_items = [
            {"role": "Button", "label": f"Brush{i}", "value": "", "bounds": [20 + 60 * i, 10, 50, 30], "enabled": True, "selected": False, "in_web_content": False, "is_tab": False}
            for i in range(6)
        ] + [
            {"role": "Edit", "label": "Chat", "value": "", "bounds": [100, 600, 400, 40], "enabled": True, "selected": False, "in_web_content": True, "is_tab": False}
        ]
        fake_cua = make_fake_cua_mod()
        uia = FakeUIAWorker(items=toolbar_items)
        server = win_mcp.CuaWindowsServer(cua_mod=fake_cua, uia_worker=uia)
        server.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})

        # Invalid stroke (<2 points) fails fast with invalid_points
        bad_stroke = server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "stroke", "points": [[100, 100]]}], "observe_after": False, "settle_ms": 0},
        )
        self.assertIn("tier=invalid_points", bad_stroke["content"][0]["text"])

        # Closed continuous stroke scales from coord_space, closes loop, and returns inline image under image=auto
        ok_stroke = server.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [{"type": "stroke", "points": [[100, 100], [200, 100], [200, 200]], "closed": True, "steps_per_segment": 4}],
                "image": "auto",
                "settle_ms": 0,
            },
        )
        self.assertEqual(len(ok_stroke["content"]), 2)
        self.assertEqual(ok_stroke["content"][1]["type"], "image")
        stroke_dispatches = [a for _, a in fake_cua.dispatched if a.get("type") == "stroke"]
        self.assertEqual(len(stroke_dispatches), 1)
        pts = stroke_dispatches[0]["points"]
        self.assertEqual(len(pts), 4)
        self.assertEqual(pts[0], pts[-1])

        # key hold_ms forwards hold duration
        server.handle_tool_call(
            "cua_act",
            {"window_id": 4242, "actions": [{"type": "key", "value": "w", "hold_ms": 250}], "observe_after": False, "settle_ms": 0},
        )
        key_dispatches = [a for _, a in fake_cua.dispatched if a.get("type") == "key"]
        self.assertEqual(key_dispatches[-1].get("hold_ms"), 250)

        # type with shift_enter_newlines skips UIA ValuePattern and forwards flag for chat newlines
        uia.calls.clear()
        server.handle_tool_call(
            "cua_act",
            {
                "window_id": 4242,
                "actions": [{"type": "type", "query": "Chat", "value": "Line 1\nLine 2", "shift_enter_newlines": True}],
                "observe_after": False,
                "settle_ms": 0,
            },
        )
        self.assertFalse(any(c[0] == "act" and c[3] == "set_value" for c in uia.calls))
        type_dispatches = [a for _, a in fake_cua.dispatched if a.get("type") == "set_value"]
        self.assertTrue(type_dispatches[-1].get("shift_enter_newlines"))

        # select_file reports select_file_dialog_still_open when dialog fails to close
        fake_cua.select_file_in_dialog = lambda wid, path: {"dialog_window_id": 900, "dialog_closed": False}
        with tempfile.TemporaryDirectory() as td:
            f = Path(td) / "asset.png"
            f.write_bytes(b"PNG")
            stuck_sf = server.handle_tool_call(
                "cua_act",
                {"window_id": 4242, "actions": [{"type": "select_file", "path": str(f)}], "observe_after": False, "settle_ms": 0},
            )
            self.assertIn("tier=select_file_dialog_still_open", stuck_sf["content"][0]["text"])
            self.assertIn("any_failed=True", stuck_sf["content"][0]["text"])

    def test_multi_agent_concurrency_locks_leases_epochs_and_parallel_rpc(self):
        with tempfile.TemporaryDirectory() as td:
            coord = win_coord.ConcurrencyCoordinator(td)

            # 1. Agent ID sanitization, PID/HID lock exclusion, and epoch monotonicity
            self.assertEqual(coord.sanitize_agent_id('  Agent "One" \n '), "Agent__One")
            self.assertIsNone(coord.sanitize_agent_id("   "))

            ep0 = coord.current_epochs(900)
            p1 = coord.acquire_pid_lock(900, timeout_s=1.0)
            self.assertIsNotNone(p1)
            ep1 = coord.current_epochs(900)
            self.assertEqual(ep1, (ep0[0], ep0[1] + 1))
            self.assertIsNone(coord.acquire_pid_lock(900, timeout_s=0.06))
            p1.unlock()
            p2 = coord.acquire_pid_lock(900, timeout_s=0.5)
            self.assertIsNotNone(p2)
            p2.unlock()

            h1 = coord.acquire_hid_lock(timeout_s=1.0)
            self.assertIsNotNone(h1)
            ep2 = coord.current_epochs(900)
            self.assertEqual(ep2[0], ep0[0] + 1)
            self.assertIsNone(coord.acquire_hid_lock(timeout_s=0.06))
            h1.unlock()

            # 2. Dead MCP process leases are automatically reaped
            dead_state = {
                "hid_epoch": ep2[0],
                "pid_epochs": {"900": ep2[1]},
                "leases": {"5555": {"owner": "ghost", "app_pid": 900, "mcp_pid": 999999, "updated_at": time.time()}},
                "activity": {},
            }
            coord.state_path.write_text(json.dumps(dead_state), encoding="utf-8")
            self.assertEqual(coord.all_lease_owners(), {})

            # 3. FocusStealPreventer yields when another agent bumps PID or HID epoch
            guard = win_input.FocusStealPreventer(coordinator=coord)
            cua_fg = make_fake_cua_mod()
            cua_fg.current_fg = 9999
            cua_fg.cursor_pos = (100, 100)
            cua_fg.get_idle_ms = lambda: 5000
            prev_fg, start_pos = guard.capture_before(4242, cua_fg, target_pid=900)
            cua_fg.current_fg = 4242
            # Simulate Agent B acquiring PID lock (bumping pid_epoch for 900)
            other_lk = coord.acquire_pid_lock(900, timeout_s=0.5)
            self.assertIsNotNone(other_lk)
            other_lk.unlock()
            guard.restore_if_stolen(prev_fg, start_pos, 4242, 900, cua_fg, schedule_trailing=False)
            self.assertEqual(cua_fg.current_fg, 4242)

            # 4. Cooperative window leases, owner= listing, conflict rejection, and scoped close
            cua_multi = make_fake_cua_mod()
            win_list = [
                {"window_id": 4242, "pid": 900, "app": "chrome", "title": "Book A", "bounds": [0, 0, 1280, 720], "focused": True, "minimized": False},
                {"window_id": 4243, "pid": 900, "app": "chrome", "title": "Book B", "bounds": [48, 36, 1280, 720], "focused": False, "minimized": False},
            ]
            cua_multi.list_windows = lambda: [dict(w) for w in win_list]
            cua_multi.open_browser_window = lambda browser, url=None, isolated=False: {"window_id": 4243}

            in_flight = 0
            max_in_flight = 0
            in_flight_lock = threading.Lock()

            def _slow_dispatch(window_id, action, cache_dir=None):
                nonlocal in_flight, max_in_flight
                with in_flight_lock:
                    in_flight += 1
                    if in_flight > max_in_flight:
                        max_in_flight = in_flight
                try:
                    time.sleep(0.12)
                    cua_multi.dispatched.append((int(window_id), dict(action)))
                    return {"center": [action.get("x", 0), action.get("y", 0)]}
                finally:
                    with in_flight_lock:
                        in_flight -= 1

            cua_multi.dispatch_window_action = _slow_dispatch
            uia = FakeUIAWorker(
                items=[{"id": "e1", "role": "Button", "label": "Publish", "value": "", "bounds": [20, 40, 120, 40], "runtime_id": "1.1"}],
                fail_act=True,
            )
            server = win_mcp.CuaWindowsServer(cua_mod=cua_multi, uia_worker=uia, coord=coord)

            # Agent A claims window 4242 via observe; Agent B spawns window 4243 via new_window
            server.handle_tool_call("cua_observe", {"window_id": 4242, "image": False, "agent_id": "agent-a"})
            nw = server.handle_tool_call("cua_windows", {"open_url": "https://example.com", "new_window": True, "agent_id": "agent-b"})
            self.assertIn("new_window_id=4243", nw["content"][0]["text"])
            self.assertIn("owner=agent-a", nw["content"][0]["text"])
            self.assertIn("owner=agent-b", nw["content"][0]["text"])

            # Agent B attempting to mutate Agent A's window fails fast without dispatching
            dispatched_before = len(cua_multi.dispatched)
            conflict = server.handle_tool_call(
                "cua_act",
                {
                    "window_id": 4242,
                    "agent_id": "agent-b",
                    "actions": [{"type": "click", "id": "e1"}],
                    "observe_after": False,
                    "settle_ms": 0,
                },
            )
            conflict_text = conflict["content"][0]["text"]
            self.assertIn("tier=window_owned_by_other_agent", conflict_text)
            self.assertIn("WINDOW LEASE CONFLICT", conflict_text)
            self.assertEqual(len(cua_multi.dispatched), dispatched_before)

            # 5. Two concurrent agents acting on two windows of SAME browser PID (900) serialize cleanly (max_in_flight == 1)
            server.handle_tool_call("cua_observe", {"window_id": 4243, "image": False, "agent_id": "agent-b"})
            results: dict[str, dict] = {}
            barrier = threading.Barrier(2)

            def _worker(tag: str, wid_target: int) -> None:
                barrier.wait(timeout=2.0)
                results[tag] = server.handle_tool_call(
                    "cua_act",
                    {
                        "window_id": wid_target,
                        "agent_id": tag,
                        "actions": [{"type": "click", "id": "e1"}],
                        "observe_after": False,
                        "settle_ms": 0,
                    },
                )

            t_a = threading.Thread(target=_worker, args=("agent-a", 4242))
            t_b = threading.Thread(target=_worker, args=("agent-b", 4243))
            t_a.start()
            t_b.start()
            t_a.join(timeout=5.0)
            t_b.join(timeout=5.0)
            self.assertEqual(max_in_flight, 1)
            self.assertIn("any_failed=False", results["agent-a"]["content"][0]["text"])
            self.assertIn("any_failed=False", results["agent-b"]["content"][0]["text"])

            # 6. Untagged cua_close_stream protects active leases; agent-scoped close touches only agent-a
            scoped = server.handle_tool_call("cua_close_stream", {})
            self.assertIn("window_id=SCOPED", scoped["content"][0]["text"])
            self.assertFalse(uia.closed)
            self.assertTrue(server.cache.get_entries(4242))
            self.assertTrue(server.cache.get_entries(4243))

            close_a = server.handle_tool_call("cua_close_stream", {"agent_id": "agent-a"})
            self.assertIn("closed agent_id=agent-a", close_a["content"][0]["text"])
            self.assertEqual(server.cache.get_entries(4242), [])
            self.assertTrue(server.cache.get_entries(4243))
            self.assertEqual(coord.all_lease_owners(), {4243: "agent-b"})

            # 7. Concurrent JSON-RPC serve_stdio: fast cua_observe overtakes slow wait_ms cua_act
            req_slow = json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": 101,
                    "method": "tools/call",
                    "params": {
                        "name": "cua_act",
                        "arguments": {
                            "window_id": 4243,
                            "agent_id": "agent-b",
                            "actions": [{"type": "wait_ms", "ms": 360}],
                            "observe_after": False,
                            "settle_ms": 0,
                        },
                    },
                }
            )
            req_fast = json.dumps(
                {
                    "jsonrpc": "2.0",
                    "id": 102,
                    "method": "tools/call",
                    "params": {
                        "name": "cua_observe",
                        "arguments": {"window_id": 4242, "image": False, "agent_id": "agent-a"},
                    },
                }
            )
            in_buf = io.BytesIO((req_slow + "\n" + req_fast + "\n").encode("utf-8"))
            out_buf = io.BytesIO()
            win_mcp.serve_stdio(server, in_buf, out_buf)
            rpc_replies = [json.loads(line) for line in out_buf.getvalue().decode("utf-8").splitlines() if line.strip()]
            self.assertEqual([r["id"] for r in rpc_replies], [102, 101])

    def test_vivaldi_ellipsis_tab_guard_aria_tab_web_type_and_nonvisual_poll_timeout(self):
        # 1. Vivaldi middle-ellipsized title must NOT falsely trip Tab Guard even when a background tab shares a substring
        full_title = "Configurações da ação de conversão - Brinvia - Google Ads - Vivaldi"
        ellipsized_title = "Configurações da ação de conver… Brinvia - Google Ads - Vivaldi"
        self.assertTrue(win_mcp.titles_match_for_tab_guard(full_title, ellipsized_title))
        self.assertTrue(win_mcp.titles_match_for_tab_guard("(2) " + full_title, ellipsized_title))
        self.assertFalse(win_mcp.titles_match_for_tab_guard(full_title, "1 HORA - VMZ - YouTube - Vivaldi"))

        tabs_and_page = [
            {"id": "e1", "role": "TabItem", "label": "Configurações da ação de conversão - Brinvia", "value": "", "bounds": [0, 0, 120, 28], "selected": True, "is_tab": True, "in_web_content": False},
            {"id": "e2", "role": "TabItem", "label": "Brinvia", "value": "", "bounds": [124, 0, 90, 28], "selected": False, "is_tab": True, "in_web_content": False},
            {"id": "e3", "role": "TabItem", "label": "YouTube", "value": "", "bounds": [218, 0, 90, 28], "selected": False, "is_tab": True, "in_web_content": False},
            {"id": "e4", "role": "Button", "label": "Expand", "value": "", "bounds": [100, 120, 120, 32], "enabled": True, "selected": False, "in_web_content": True},
            {"id": "e5", "role": "Edit", "label": "Web React Input", "value": "", "bounds": [100, 180, 240, 32], "enabled": True, "selected": False, "in_web_content": True},
            {"id": "e6", "role": "TabItem", "label": "Campaign settings", "value": "", "bounds": [100, 240, 140, 30], "enabled": True, "selected": False, "is_tab": True, "in_web_content": True},
        ]

        cua_v = make_fake_cua_mod(title=full_title, img_size=(1280, 720))
        _orig_list = cua_v.list_windows

        def _vivaldi_list():
            wins = _orig_list()
            for w in wins:
                w["app"] = "vivaldi"
            return wins

        cua_v.list_windows = _vivaldi_list
        uia_v = FakeUIAWorker(tabs_and_page)
        srv = win_mcp.CuaWindowsServer(cua_mod=cua_v, uia_worker=uia_v)
        try:
            srv.handle_tool_call("cua_observe", {"window_id": 4242, "image": False})
            # Live title now middle-ellipsized by Vivaldi: must NOT abort with user_switched_tab
            cua_v.title = ellipsized_title
            res_same = srv.handle_tool_call(
                "cua_act",
                {"window_id": 4242, "actions": [{"type": "click", "id": "e4"}], "image": "never", "settle_ms": 0},
            )
            txt_same = res_same["result"]["content"][0]["text"] if "result" in res_same else res_same["content"][0]["text"]
            self.assertNotIn("user_switched_tab", txt_same)
            self.assertIn("ok=True", txt_same)

            # 2. Switching browser tab to YouTube MUST block clicking an in-page ARIA role="tab" ("Campaign settings")
            cua_v.title = "1 HORA - VMZ - YouTube - Vivaldi"
            res_aria = srv.handle_tool_call(
                "cua_act",
                {"window_id": 4242, "actions": [{"type": "click", "query": "Campaign settings", "role": "tab"}], "image": "auto", "settle_ms": 0},
            )
            txt_aria = res_aria["content"][0]["text"]
            self.assertIn("tier=user_switched_tab", txt_aria)
            self.assertIn("--- TAB GUARD ---", txt_aria)

            # 3. Typing into an in_web_content input must NOT use direct UIA ValuePattern.SetValue (preserves React events)
            cua_v.title = ellipsized_title
            res_type = srv.handle_tool_call(
                "cua_act",
                {"window_id": 4242, "actions": [{"type": "type", "id": "e5", "value": "React Value"}], "image": "never", "settle_ms": 0},
            )
            txt_type = res_type["content"][0]["text"]
            self.assertIn("tier=tier3_win32_text", txt_type)
            self.assertNotIn("tier1_uia_value", txt_type)

            # 4. wait_text timeout (uia_poll) on rich DOM page must omit JPEG under image="auto"
            res_poll = srv.handle_tool_call(
                "cua_act",
                {"window_id": 4242, "actions": [{"type": "wait_text", "query": "__NeverAppears__", "ms": 100}], "image": "auto", "settle_ms": 0},
            )
            self.assertEqual(len(res_poll["content"]), 1)
            self.assertIn("image=omitted", res_poll["content"][0]["text"])
            self.assertIn("tier=uia_poll", res_poll["content"][0]["text"])

            # 5. Crop-before-scale capture_prepared_pil preserves exact requested crop dimensions
            cropped = win_mcp.capture_prepared_pil(cua_v, 4242, max_edge=640, crop=[20, 10, 160, 120], target_coord_size=(640, 360))
            self.assertEqual(cropped.size, (160, 120))
        finally:
            srv.close()

        # 6. Per-PID FocusStealPreventer disarm does not clear sibling PID tokens
        fg = win_mcp.FocusStealPreventer()
        fg._tokens_by_pid[101] = 1
        fg._tokens_by_pid[202] = 2
        fg.disarm(pid=101)
        self.assertNotIn(101, fg._tokens_by_pid)
        self.assertEqual(fg._tokens_by_pid.get(202), 2)


@unittest.skipUnless(sys.platform == "win32", "Requires Windows desktop")
class LiveWindowsMcpIntegrationTests(unittest.TestCase):
    def _rpc(self, proc, req_id, method, params=None):
        msg = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            msg["params"] = params
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()
        line = proc.stdout.readline()
        self.assertTrue(line, f"EOF waiting for response to {method}")
        return json.loads(line)

    def test_self_check_reports_windows_capabilities(self):
        script = WINDOWS_MCP_DIR / "cua_windows_mcp.py"
        proc = subprocess.run([sys.executable, str(script), "--self-check"], capture_output=True, text=True, check=True, timeout=15)
        info = json.loads(proc.stdout)
        for key in (
            "window_cua_loaded",
            "uia_worker_supported",
            "uia_worker_alive",
            "dpi_aware_v2",
            "interactive_desktop",
            "oleacc_available",
            "printwindow_available",
            "sendinput_available",
            "overlay_available",
        ):
            self.assertIn(key, info)
            self.assertIsInstance(info[key], bool)
        self.assertTrue(info["window_cua_loaded"])
        self.assertTrue(info["uia_worker_alive"])

    def test_live_virtual_cursor_overlay_does_not_steal_focus_or_appear_in_windows(self):
        cua_mod = win_mcp.load_window_cua()
        fg_before = cua_mod.get_foreground_window()
        ov = win_overlay.WinVirtualCursorOverlay(enabled=True)
        try:
            ov.move_and_pulse(240, 240, click=True)
            time.sleep(0.18)
            fg_during = cua_mod.get_foreground_window()
            self.assertEqual(fg_during, fg_before)
            wins = cua_mod.list_windows()
            self.assertGreater(len(wins), 0)
            self.assertFalse(any("CuaWinOverlay" in str(w.get("title") or "") for w in wins))
            ov.hide_now()
            time.sleep(0.05)
        finally:
            ov.close()

    def test_mcp_initialize_tools_observe_cold_warm_act_and_clean_exit(self):
        script = WINDOWS_MCP_DIR / "cua_windows_mcp.py"
        proc = subprocess.Popen(
            [sys.executable, str(script), "--mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env={**os.environ, "CUA_DISABLE_OVERLAY": "1"},
        )
        try:
            init = self._rpc(proc, 1, "initialize", {"protocolVersion": "2025-03-26"})
            self.assertEqual(init["result"]["serverInfo"]["name"], "cua")

            proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
            proc.stdin.flush()

            tools_resp = self._rpc(proc, 2, "tools/list")
            self.assertEqual([t["name"] for t in tools_resp["result"]["tools"]], ["cua_windows", "cua_observe", "cua_act", "cua_close_stream"])

            win_resp = self._rpc(proc, 3, "tools/call", {"name": "cua_windows", "arguments": {}})
            win_text = win_resp["result"]["content"][0]["text"]
            self.assertIn("wid=", win_text)

            wid = None
            for ln in win_text.splitlines()[1:]:
                if "MINIMIZED" in ln:
                    continue
                for tok in ln.split():
                    if tok.startswith("wid="):
                        wid = int(tok.split("=", 1)[1])
                        break
                if wid:
                    break
            if wid is None:
                self.skipTest("No non-minimized desktop window open")

            t0 = time.perf_counter()
            obs1 = self._rpc(proc, 4, "tools/call", {"name": "cua_observe", "arguments": {"window_id": wid, "image": True, "max_edge": 1280}})
            t1 = time.perf_counter()
            content1 = obs1["result"]["content"]
            self.assertIn("coord_space=", content1[0]["text"])
            self.assertGreaterEqual(len(content1), 2)
            self.assertEqual(content1[1]["type"], "image")
            with Image.open(io.BytesIO(base64.b64decode(content1[1]["data"]))) as im:
                self.assertLessEqual(max(im.size), 1280)

            with tempfile.TemporaryDirectory() as tmpdir:
                saved_png = Path(tmpdir) / "crop.png"
                t2 = time.perf_counter()
                obs2 = self._rpc(
                    proc,
                    5,
                    "tools/call",
                    {"name": "cua_observe", "arguments": {"window_id": wid, "image": True, "crop": [0, 0, 320, 200], "save_path": str(saved_png)}},
                )
                t3 = time.perf_counter()
                self.assertIn(f"saved={saved_png.resolve()}", obs2["result"]["content"][0]["text"])
                with Image.open(saved_png) as crop_im:
                    self.assertEqual(crop_im.size, (320, 200))

            with tempfile.TemporaryDirectory() as tmpdir2:
                collage_png = Path(tmpdir2) / "collage.png"
                act = self._rpc(
                    proc,
                    6,
                    "tools/call",
                    {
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
                            "settle_ms": 60,
                        },
                    },
                )
                act_text = act["result"]["content"][0]["text"]
                self.assertIn("title=", act_text)
                self.assertIn("executed=3", act_text)
                self.assertIn(f"collage_saved={collage_png.resolve()}", act_text)
                with Image.open(collage_png) as col_im:
                    self.assertLessEqual(col_im.width, 1536)
                    self.assertGreater(col_im.width, 320)

            neg = self._rpc(
                proc,
                7,
                "tools/call",
                {
                    "name": "cua_act",
                    "arguments": {
                        "window_id": wid,
                        "actions": [{"type": "click", "query": "__CUA_NoSuchElement_XYZ__", "role": "tab"}, {"type": "wait_ms", "ms": 15}],
                        "observe_after": False,
                        "image": "never",
                        "settle_ms": 0,
                    },
                },
            )
            neg_text = neg["result"]["content"][0]["text"]
            self.assertIn("any_failed=True", neg_text)
            self.assertIn("tier=target_not_found", neg_text)
            self.assertIn("tier=skipped_after_failure", neg_text)

            close = self._rpc(proc, 8, "tools/call", {"name": "cua_close_stream", "arguments": {"window_id": wid}})
            self.assertIn(f"window_id={wid}", close["result"]["content"][0]["text"])
            print(f"\n[cua Win MCP] cold_observe={(t1 - t0) * 1000:.1f}ms, warm_observe={(t3 - t2) * 1000:.1f}ms")
        finally:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
            rc = proc.wait(timeout=8)
            if proc.stdout:
                proc.stdout.close()
            if proc.stderr:
                proc.stderr.close()
            self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
