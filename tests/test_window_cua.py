import ctypes
import importlib.util
import json
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from PIL import Image


_TESTS_PARENT = Path(__file__).resolve().parents[1]
SCRIPT = next(
    (
        cand
        for cand in (
            _TESTS_PARENT / "scripts" / "window_cua.py",
            _TESTS_PARENT / "skills" / "computer-use" / "scripts" / "window_cua.py",
        )
        if cand.is_file()
    ),
    _TESTS_PARENT / "scripts" / "window_cua.py",
)
SPEC = importlib.util.spec_from_file_location("window_cua", SCRIPT)
window_cua = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(window_cua)


class WindowCuaTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        env_patcher = patch.dict(window_cua.os.environ, {"CUA_DISABLE_DRIVER": "1"}, clear=False)
        env_patcher.start()
        self.addCleanup(env_patcher.stop)

    def test_pack_lparam_and_validate_actions_enforce_bounds_and_extended_vocabulary(self):
        self.assertEqual(window_cua.pack_lparam(240, 180), (180 << 16) | 240)
        sample_file = self.root / "manuscript.pdf"
        sample_file.write_bytes(b"%PDF-1.4")
        valid = [
            {"type": "move", "element": 1},
            {"type": "move", "x": 15, "y": 25},
            {"type": "click", "x": 10, "y": 20, "button": "right", "double": False, "hold_ms": 120},
            {"type": "click", "element": 2, "button": "left", "double": True},
            {"type": "drag", "from_x": 100, "from_y": 120, "to_x": 220, "to_y": 120, "steps": 8, "hold_ms": 60},
            {"type": "drag", "from_element": 1, "to_element": 2},
            {"type": "scroll", "x": 10, "y": 20, "delta": -120},
            {"type": "scroll", "element": 3, "delta": 240},
            {"type": "set_value", "element": 1, "value": "hello", "submit": True},
            {"type": "paste", "element": 2, "value": "pasted text"},
            {"type": "text", "value": "query"},
            {"type": "key", "code": 13},
            {"type": "key", "key": "cmd+shift+g"},
            {"type": "ax_action", "element": 4, "action": "AXShowMenu"},
            {"type": "select_file", "path": str(sample_file), "element": 5},
            {"type": "wait_ms", "ms": 250},
            {"type": "wait_change", "ms": 1200},
        ]
        normalized = window_cua.validate_actions(valid)
        self.assertEqual(len(normalized), 17)
        self.assertEqual(normalized[2]["hold_ms"], 120)
        self.assertEqual(normalized[4]["steps"], 8)
        self.assertTrue(normalized[8].get("submit"))
        self.assertEqual(normalized[12]["key"], "cmd+shift+g")
        self.assertEqual(normalized[14]["path"], str(sample_file.resolve()))

        templates_dir = SCRIPT.parents[1] / "templates"
        for tpl_name in ("scout-screens.json", "record-scenario.json"):
            tpl_path = templates_dir / tpl_name
            self.assertTrue(tpl_path.is_file(), f"Missing template {tpl_path}")
            loaded_tpl = window_cua.load_actions_from_cli(None, tpl_path)
            self.assertGreaterEqual(len(loaded_tpl), 2)

        invalid_batches = [
            [],
            [{"type": "click", "x": 1, "y": 1}] * (window_cua.MAX_ACTIONS + 1),
            [{"type": "drag", "from_x": 10, "from_y": 10, "to_x": 10, "to_y": 20, "steps": 0}],
            [{"type": "drag", "from_x": 10, "from_y": 10}],
            [{"type": "click", "x": 10, "y": 10, "hold_ms": 5000}],
            [{"type": "key", "key": "ctrl+"}],
            [{"type": "move", "x": -1, "y": 5}],
            [{"type": "click", "x": -1, "y": 10}],
            [{"type": "click", "x": True, "y": 10}],
            [{"type": "click", "element": 0}],
            [{"type": "click", "element": 501}],
            [{"type": "click", "x": 10, "y": 10, "button": "side"}],
            [{"type": "scroll", "x": 10, "y": 10, "delta": 0}],
            [{"type": "set_value", "element": 0, "value": "x"}],
            [{"type": "set_value", "element": 1, "value": 123}],
            [{"type": "paste", "value": ""}],
            [{"type": "text", "value": ""}],
            [{"type": "key", "code": 0}],
            [{"type": "key", "key": ""}],
            [{"type": "ax_action", "element": 1, "action": "AXDeleteSystem"}],
            [{"type": "select_file", "path": str(self.root / "missing.pdf")}],
            [{"type": "select_file", "path": str(self.root)}],
            [{"type": "wait_ms", "ms": 6000}],
            [{"type": "wait_change", "ms": 20}],
            [{"type": "unknown"}],
        ]
        for batch in invalid_batches:
            with self.subTest(batch=batch), self.assertRaises(ValueError):
                window_cua.validate_actions(batch)

    def test_web_content_prioritization_filters_browser_tabs_and_applies_query(self):
        raw_vivaldi_elements = [
            {"role": "AXButton", "label": "Back", "value": "", "bounds": [10, 10, 24, 24], "enabled": True, "in_web_content": False},
            {"role": "AXRadioButton", "label": "Inactive Tab 1", "value": "", "bounds": [0, 80, 30, 30], "enabled": True, "in_web_content": False},
            {"role": "AXTabGroup", "label": "Tabs", "value": "", "bounds": [0, 50, 34, 600], "enabled": True, "in_web_content": False},
            {"role": "AXButton", "label": "Upload Manuscript", "value": "", "bounds": [320, 240, 140, 36], "enabled": True, "in_web_content": True, "element_token": "tok-upload"},
            {"role": "AXTextField", "label": "Book Title", "value": "My Book", "bounds": [320, 160, 240, 32], "enabled": True, "in_web_content": True, "element_token": "tok-title"},
        ]
        filtered = window_cua._filter_and_prioritize_elements(raw_vivaldi_elements, max_elements=10, include_chrome=False)
        labels = [item["label"] for item in filtered]
        self.assertEqual(labels, ["Upload Manuscript", "Book Title"])
        self.assertEqual(filtered[0]["index"], 1)
        self.assertEqual(filtered[0]["element_token"], "tok-upload")
        self.assertNotIn("Back", labels)
        self.assertNotIn("Inactive Tab 1", labels)
        self.assertNotIn("Tabs", labels)

        tiered_and_empty = [
            {"role": "AXLink", "label": "Terms", "value": "", "bounds": [10, 800, 50, 20], "enabled": True, "in_web_content": True, "content_tier": 2},
            {"role": "AXLink", "label": "", "value": "", "bounds": [50, 800, 20, 20], "enabled": True, "in_web_content": True, "content_tier": 1},
            {"role": "AXTextField", "label": "", "value": "", "bounds": [100, 120, 200, 30], "enabled": True, "in_web_content": True, "content_tier": 1},
            {"role": "AXButton", "label": "Save", "value": "", "bounds": [100, 200, 90, 32], "enabled": True, "in_web_content": True, "content_tier": 0},
        ]
        prioritized = window_cua._filter_and_prioritize_elements(tiered_and_empty, max_elements=10, include_chrome=False)
        self.assertEqual([(e["role"], e["label"]) for e in prioritized], [("AXButton", "Save"), ("AXTextField", ""), ("AXLink", "Terms")])

        queried = window_cua._filter_and_prioritize_elements(raw_vivaldi_elements, max_elements=10, query="manuscript", include_chrome=False)
        self.assertEqual(len(queried), 1)
        self.assertEqual(queried[0]["label"], "Upload Manuscript")
        self.assertEqual(queried[0]["index"], 1)

        with_chrome = window_cua._filter_and_prioritize_elements(raw_vivaldi_elements, max_elements=10, include_chrome=True)
        self.assertEqual(len(with_chrome), 5)

    def test_ignored_window_owner_excludes_cua_driver_overlay(self):
        self.assertTrue(window_cua._is_ignored_window_owner("cua-driver"))
        self.assertTrue(window_cua._is_ignored_window_owner("CuaDriver - Overlay"))
        self.assertFalse(window_cua._is_ignored_window_owner("Vivaldi - Amazon KDP"))

    def test_inspect_window_renders_som_badges_caches_snapshot_and_computes_incremental_diff(self):
        cache_dir = self.root / "snapshots"
        som_first = self.root / "som-first.png"
        som_second = self.root / "som-second.png"

        def fake_capture(wid, out_path):
            dest = window_cua.prepare_output_file(out_path)
            Image.new("RGBA", (200, 120), (30, 30, 30, 255)).save(dest, format="PNG")
            return {"window_id": wid, "output": str(dest), "size": [200, 120], "focus_preserved": True}

        first_elements = [
            {"index": 1, "role": "AXTextField", "label": "Search", "value": "", "bounds": [10, 15, 80, 24], "center": [50, 27], "enabled": True},
            {"index": 2, "role": "AXButton", "label": "Submit", "value": "", "bounds": [100, 15, 60, 24], "center": [130, 27], "enabled": True},
        ]
        second_elements = [
            {"index": 1, "role": "AXTextField", "label": "Search", "value": "hello", "bounds": [10, 15, 80, 24], "center": [50, 27], "enabled": True},
            {"index": 2, "role": "AXStaticText", "label": "1 result", "value": "", "bounds": [10, 55, 120, 20], "center": [70, 65], "enabled": True},
        ]

        with (
            patch.object(window_cua, "get_foreground_window", return_value=321),
            patch.object(window_cua, "capture_window", side_effect=fake_capture),
            patch.object(window_cua, "extract_window_elements", side_effect=[first_elements, second_elements]),
        ):
            res1 = window_cua.inspect_window(42, output_path=som_first, mode="som", cache_dir=cache_dir)
            res2 = window_cua.inspect_window(42, output_path=som_second, mode="som", cache_dir=cache_dir)

        self.assertEqual(res1["element_count"], 2)
        self.assertFalse(res1["diff"]["has_previous"])
        self.assertEqual(len(res1["diff"]["added"]), 2)
        self.assertTrue(res1["focus_preserved"])
        with Image.open(som_first) as annotated:
            self.assertEqual(annotated.getpixel((10, 15))[:3], (255, 59, 48))

        self.assertTrue(res2["diff"]["has_previous"])
        self.assertEqual(len(res2["diff"]["changed"]), 1)
        self.assertEqual(res2["diff"]["changed"][0]["value"], "hello")
        self.assertEqual(len(res2["diff"]["added"]), 1)
        self.assertEqual(res2["diff"]["added"][0]["label"], "1 result")
        self.assertEqual(len(res2["diff"]["removed"]), 1)
        self.assertEqual(res2["diff"]["removed"][0]["label"], "Submit")

        game_out = self.root / "game-grid.png"
        with (
            patch.object(window_cua, "get_foreground_window", return_value=321),
            patch.object(window_cua, "capture_window", side_effect=fake_capture),
            patch.object(window_cua, "extract_window_elements", return_value=[]),
        ):
            res_game = window_cua.inspect_window(42, output_path=game_out, mode="som", cache_dir=cache_dir)
        self.assertEqual(res_game["element_count"], 0)
        self.assertTrue(res_game["capture"].get("coordinate_grid"))
        with Image.open(game_out) as gridded:
            self.assertNotEqual(gridded.getpixel((100, 60))[:3], (30, 30, 30))

    def test_element_indexed_actions_and_wait_change_resolve_against_snapshot(self):
        cache_dir = self.root / "snapshots"
        elements = [
            {"index": 1, "hwnd": 9001, "role": "Edit", "label": "Query", "value": "", "bounds": [20, 30, 100, 20], "center": [70, 40], "enabled": True},
            {"index": 2, "hwnd": 9002, "role": "Button", "label": "Go", "value": "", "bounds": [130, 30, 50, 20], "center": [155, 40], "enabled": True},
        ]
        window_cua.save_window_snapshot(55, {"window_id": 55, "elements": elements}, cache_dir=cache_dir)
        resolved = window_cua.resolve_element_from_snapshot_or_live(55, 2, cache_dir=cache_dir)
        self.assertEqual(resolved["center"], [155, 40])

        changed_elements = [
            {"index": 1, "hwnd": 9001, "role": "Edit", "label": "Query", "value": "done", "bounds": [20, 30, 100, 20], "center": [70, 40], "enabled": True},
        ]
        with patch.object(window_cua, "extract_window_elements", side_effect=[elements, changed_elements]) as ext_mock:
            window_cua.dispatch_window_action(55, {"type": "wait_change", "ms": 500}, cache_dir=cache_dir)
        self.assertEqual(ext_mock.call_count, 2)

    def test_background_batch_preserves_focus_chains_capture_and_renders_agent_cursor_reticle(self):
        dispatched = []
        out_file = self.root / "after.png"

        def fake_capture(wid, out_path):
            dest = window_cua.prepare_output_file(out_path)
            Image.new("RGBA", (200, 150), (20, 20, 20, 255)).save(dest, format="PNG")
            return {"window_id": wid, "output": str(dest), "size": [200, 150], "focus_preserved": True}

        with (
            patch.object(window_cua, "get_foreground_window", return_value=999),
            patch.object(window_cua, "get_cursor_pos", return_value=(50, 50)),
            patch.object(window_cua, "dispatch_window_action", side_effect=lambda wid, act: dispatched.append((wid, act["type"]))),
            patch.object(window_cua, "capture_window", side_effect=fake_capture) as cap_mock,
            patch.object(window_cua, "restore_foreground_window") as restore_mock,
        ):
            result = window_cua.execute_batch(
                101,
                [{"type": "click", "x": 60, "y": 70}, {"type": "text", "value": "ok"}],
                mode="background",
                capture_after=out_file,
            )
        self.assertEqual(dispatched, [(101, "click"), (101, "text")])
        self.assertEqual(result["executed_actions"], 2)
        self.assertTrue(result["focus_preserved"])
        self.assertFalse(result["aborted_on_user_input"])
        self.assertEqual(result["capture_after"]["agent_cursor"], [60, 70])
        with Image.open(out_file) as img:
            self.assertEqual(img.getpixel((60, 70))[:3], (255, 59, 48))
        cap_mock.assert_called_once_with(101, out_file)
        restore_mock.assert_not_called()

        fg_states = iter([999, 101, 999, 999, 999])
        restored_bg = []
        with (
            patch.object(window_cua, "get_foreground_window", side_effect=lambda: next(fg_states)),
            patch.object(window_cua, "get_cursor_pos", return_value=(50, 50)),
            patch.object(window_cua, "dispatch_window_action"),
            patch.object(window_cua, "restore_foreground_window", side_effect=lambda w: restored_bg.append(w)),
        ):
            res_self_act = window_cua.execute_batch(
                101,
                [{"type": "set_value", "element": 1, "value": "x"}, {"type": "click", "element": 2}],
                mode="background",
            )
        self.assertEqual(restored_bg, [999])
        self.assertTrue(res_self_act["focus_preserved"])

        fg_third_window = iter([999, 888, 888, 888])
        restored_third = []
        with (
            patch.object(window_cua, "get_foreground_window", side_effect=lambda: next(fg_third_window)),
            patch.object(window_cua, "get_cursor_pos", return_value=(50, 50)),
            patch.object(window_cua, "dispatch_window_action"),
            patch.object(window_cua, "restore_foreground_window", side_effect=lambda w: restored_third.append(w)),
        ):
            window_cua.execute_batch(101, [{"type": "click", "element": 2}], mode="background")
        self.assertEqual(restored_third, [])

    def test_select_file_in_dialog_automates_macos_and_windows_paths_without_folder_browsing(self):
        book_file = self.root / "cover.png"
        book_file.write_bytes(b"png-bytes")

        class FakeSelectClient:
            def __init__(self, fail_lease: bool = False):
                self.fail_lease = fail_lease
                self.calls = []

            def has_inspected(self, wid):
                return int(wid) == 42

            def act(self, wid, actions, allow_activate=False, timeout=20.0):
                self.calls.append((int(wid), list(actions), allow_activate))
                if self.fail_lease:
                    return {
                        "content": [{
                            "type": "text",
                            "text": (
                                "wid=42 executed=1 any_failed=true\n"
                                "  - select_file: ok=false tier=window_owned_by_other_agent\n"
                                "--- WINDOW LEASE CONFLICT ---\n"
                                "Window 42 is actively leased by another agent (owner=kdp-1)."
                            ),
                        }],
                        "isError": False,
                    }
                return {"content": [{"type": "text", "text": "wid=42 executed=1 any_failed=false\n  - select_file: ok=true tier=tier3_ax_select_file"}], "isError": False}

        # Native macOS cua select_file is tried FIRST with atomic trigger id, never calling osascript or touching clipboard
        native_ok = FakeSelectClient()
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=777),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=native_ok),
            patch.object(window_cua, "_write_clipboard_text") as clip_mock,
            patch.object(window_cua.subprocess, "run") as sub_mock,
        ):
            info = window_cua.select_file_in_dialog(42, str(book_file), trigger_cua_id="e7", agent_id="kdp-1")
        self.assertEqual(info["method"], "native_macos_cua_select_file")
        self.assertEqual(native_ok.calls[0][1][0], {"type": "select_file", "path": str(book_file.resolve()), "id": "e7"})
        self.assertTrue(native_ok.calls[0][2])
        clip_mock.assert_not_called()
        sub_mock.assert_not_called()

        # Lease conflict raises immediately instead of falling through to osascript
        native_conflict = FakeSelectClient(fail_lease=True)
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=777),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=native_conflict),
            patch.object(window_cua.subprocess, "run") as sub_conflict_mock,
        ):
            with self.assertRaises(ValueError) as ctx:
                window_cua.select_file_in_dialog(42, str(book_file))
        self.assertIn("WINDOW LEASE CONFLICT", str(ctx.exception))
        self.assertIn("window_owned_by_other_agent", str(ctx.exception))
        sub_conflict_mock.assert_not_called()

        # osascript fallback works cleanly when native macOS cua binary is unavailable
        clipboard_writes = []
        restored_focus = []
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=777),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=None),
            patch.object(window_cua, "get_foreground_window", return_value=500),
            patch.object(window_cua, "restore_foreground_window", side_effect=lambda w: restored_focus.append(w)),
            patch.object(window_cua, "_read_clipboard_text", return_value="original-clip"),
            patch.object(window_cua, "_write_clipboard_text", side_effect=lambda v: clipboard_writes.append(v) or True),
            patch.object(window_cua.Path, "is_file", return_value=True),
            patch.object(window_cua.subprocess, "run", return_value=subprocess.CompletedProcess(["osascript"], 0, "", "")),
        ):
            sheet_info = window_cua.select_file_in_dialog(42, str(book_file))
        self.assertEqual(sheet_info["method"], "macos_go_to_file_sheet")
        self.assertEqual(clipboard_writes, [str(book_file.resolve()), "original-clip"])
        self.assertEqual(restored_focus, [500])

        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "_select_file_windows", return_value={"dialog_window_id": 88, "edit_hwnd": 1148, "ok_hwnd": 1, "path": str(book_file.resolve())}) as win_mock,
        ):
            win_info = window_cua.select_file_in_dialog(88, str(book_file))
        win_mock.assert_called_once_with(88, str(book_file.resolve()))
        self.assertEqual(win_info["edit_hwnd"], 1148)

    def test_windows_uia_fallback_browser_resolution_and_macos_native_key_dispatch(self):
        cache_dir = self.root / "snapshots"
        uia_elements = [
            {
                "index": 1,
                "role": "Edit",
                "label": "Title",
                "value": "",
                "bounds": [40, 80, 200, 30],
                "center": [140, 95],
                "enabled": True,
                "runtime_id": "42.1001.7",
                "in_web_content": True,
            },
            {
                "index": 2,
                "role": "Button",
                "label": "Publish",
                "value": "",
                "bounds": [40, 140, 120, 36],
                "center": [100, 158],
                "enabled": True,
                "runtime_id": "42.1001.8",
                "in_web_content": True,
            },
        ]
        window_cua.save_window_snapshot(77, {"window_id": 77, "elements": uia_elements}, cache_dir=cache_dir)

        invoked = []

        class FakeUser32:
            def IsWindow(self, _hwnd):
                return True

        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "_invoke_windows_uia_action", side_effect=lambda wid, rid, kind, **kw: invoked.append((wid, rid, kind, kw.get("value"))) or True),
            patch.object(window_cua.ctypes, "windll", create=True) as windll_mock,
        ):
            windll_mock.user32 = FakeUser32()
            window_cua.dispatch_window_action(77, {"type": "set_value", "element": 1, "value": "My Book"}, cache_dir=cache_dir)
            window_cua.dispatch_window_action(77, {"type": "click", "element": 2, "button": "left", "double": False}, cache_dir=cache_dir)

        self.assertEqual(invoked, [(77, "42.1001.7", "set_value", "My Book"), (77, "42.1001.8", "click", None)])

        sent_messages = []
        posted_messages = []
        clip_history = []

        class FakePasteUser32:
            def IsWindow(self, _hwnd):
                return True

            def GetWindowRect(self, _hwnd, rect_ptr):
                r = ctypes.cast(rect_ptr, ctypes.POINTER(window_cua.RECT)).contents
                r.left, r.top, r.right, r.bottom = 0, 0, 400, 300
                return True

            def SendMessageW(self, hwnd, msg, wparam, lparam):
                sent_messages.append((int(hwnd.value if hasattr(hwnd, "value") else hwnd), int(msg)))
                return 0

            def PostMessageW(self, hwnd, msg, wparam, lparam):
                posted_messages.append((int(hwnd.value if hasattr(hwnd, "value") else hwnd), int(msg), int(wparam)))
                return True

        web_only_elements = [
            {
                "index": 1,
                "hwnd": 0,
                "role": "Edit",
                "label": "Web Input",
                "value": "",
                "bounds": [30, 50, 120, 24],
                "center": [90, 62],
                "enabled": True,
                "in_web_content": True,
            }
        ]
        window_cua.save_window_snapshot(78, {"window_id": 78, "elements": web_only_elements}, cache_dir=cache_dir)
        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "_read_clipboard_text", return_value="prior-user-clip"),
            patch.object(window_cua, "_write_clipboard_text", side_effect=lambda v: clip_history.append(v) or True),
            patch.object(window_cua.ctypes, "windll", create=True) as windll_paste,
        ):
            windll_paste.user32 = FakePasteUser32()
            window_cua.dispatch_window_action(78, {"type": "paste", "element": 1, "value": "hi"}, cache_dir=cache_dir)

        self.assertEqual(clip_history, ["hi", "prior-user-clip"])
        self.assertNotIn((78, window_cua.WM_SETTEXT), sent_messages)
        self.assertIn((78, window_cua.WM_PASTE), sent_messages)

        fake_vivaldi = self.root / "Vivaldi" / "Application" / "vivaldi.exe"
        fake_vivaldi.parent.mkdir(parents=True, exist_ok=True)
        fake_vivaldi.write_bytes(b"MZ")
        with (
            patch.object(window_cua.shutil, "which", return_value=None),
            patch.dict(window_cua.os.environ, {"LOCALAPPDATA": str(self.root)}, clear=False),
        ):
            resolved_exe = window_cua._resolve_windows_browser_executable("vivaldi")
        self.assertEqual(resolved_exe, str(fake_vivaldi))

        posted_keys = []
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=None),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=555),
            patch.object(window_cua, "_post_macos_key_to_pid", side_effect=lambda pid, kc, mods=None: posted_keys.append((pid, kc, mods)) or True),
        ):
            window_cua.dispatch_window_action(555, {"type": "key", "key": "cmd+shift+g"}, cache_dir=cache_dir)
            window_cua.dispatch_window_action(555, {"type": "key", "key": "Return"}, cache_dir=cache_dir)
        self.assertEqual(posted_keys, [(555, 5, ["cmd", "shift"]), (555, 36, None)])

    def test_foreground_burst_requires_user_idle_and_restores_focus_and_cursor(self):
        with (
            patch.object(window_cua, "get_foreground_window", return_value=500),
            patch.object(window_cua, "get_cursor_pos", return_value=(100, 200)),
            patch.object(window_cua, "get_idle_ms", return_value=400),
        ):
            with self.assertRaises(ValueError):
                window_cua.execute_batch(777, [{"type": "key", "code": 13}], mode="foreground-burst", min_idle_ms=1500)

        focus_calls = []
        cursor_calls = []
        with (
            patch.object(window_cua, "get_foreground_window", return_value=500),
            patch.object(window_cua, "get_cursor_pos", return_value=(100, 200)),
            patch.object(window_cua, "get_idle_ms", return_value=2500),
            patch.object(window_cua, "_get_physical_keyboard_idle_ms", return_value=2500),
            patch.object(window_cua, "restore_foreground_window", side_effect=lambda wid: focus_calls.append(wid)),
            patch.object(window_cua, "set_cursor_pos", side_effect=lambda pos: cursor_calls.append(pos)),
            patch.object(window_cua, "dispatch_window_action"),
        ):
            result = window_cua.execute_batch(777, [{"type": "key", "code": 13}], mode="foreground-burst", min_idle_ms=1500)
        self.assertEqual(result["executed_actions"], 1)
        self.assertEqual(focus_calls, [777, 500])
        self.assertEqual(cursor_calls, [(100, 200)])

    def test_foreground_burst_aborts_immediately_if_user_moves_cursor(self):
        cursor_states = iter([(10, 10), (10, 10), (45, 90)])
        with (
            patch.object(window_cua, "get_foreground_window", return_value=500),
            patch.object(window_cua, "get_cursor_pos", side_effect=lambda: next(cursor_states)),
            patch.object(window_cua, "get_idle_ms", return_value=3000),
            patch.object(window_cua, "_get_physical_keyboard_idle_ms", return_value=3000),
            patch.object(window_cua, "restore_foreground_window"),
            patch.object(window_cua, "set_cursor_pos"),
            patch.object(window_cua, "dispatch_window_action") as dispatch_mock,
        ):
            result = window_cua.execute_batch(
                777,
                [{"type": "click", "x": 10, "y": 10}, {"type": "key", "code": 13}],
                mode="foreground-burst",
                min_idle_ms=1000,
            )
        self.assertEqual(result["executed_actions"], 1)
        self.assertTrue(result["aborted_on_user_input"])
        self.assertEqual(dispatch_mock.call_count, 1)

    def test_prepare_output_file_rejects_existing_path(self):
        existing = self.root / "existing.png"
        existing.write_bytes(b"png")
        with self.assertRaises(ValueError):
            window_cua.prepare_output_file(existing)
        self.assertEqual(existing.read_bytes(), b"png")

    def test_sweep_validation_dir_enforces_ephemeral_bounds_and_rolls_batch_outputs(self):
        val_dir = self.root / ".tmp" / "validation"
        val_dir.mkdir(parents=True)
        stale_mp4 = val_dir / "demo-01.mp4"
        stale_png = val_dir / "contact-sheet.png"
        stale_json = val_dir / "generation.json"
        keep_note = val_dir / "README.txt"
        stale_mp4.write_bytes(b"old-mp4")
        stale_png.write_bytes(b"old-png")
        stale_json.write_text("{}", encoding="utf-8")
        keep_note.write_text("keep", encoding="utf-8")

        def fake_capture(wid, out_path):
            dest = window_cua.prepare_output_file(out_path)
            Image.new("RGBA", (160, 120), (25, 25, 25, 255)).save(dest, format="PNG")
            return {"window_id": wid, "output": str(dest), "size": [160, 120], "focus_preserved": True}

        with (
            patch.object(window_cua, "get_foreground_window", return_value=111),
            patch.object(window_cua, "get_cursor_pos", return_value=(10, 10)),
            patch.object(window_cua, "dispatch_window_action"),
            patch.object(window_cua, "capture_window", side_effect=fake_capture),
        ):
            res = window_cua.execute_batch(
                42,
                [{"type": "click", "x": 30, "y": 40}],
                mode="background",
                capture_after=stale_png,
                sweep_dir=val_dir,
            )
        self.assertEqual(res["swept_validation"]["removed_count"], 3)
        self.assertFalse(stale_mp4.exists())
        self.assertFalse(stale_json.exists())
        self.assertTrue(stale_png.is_file())
        self.assertEqual(keep_note.read_text(encoding="utf-8"), "keep")

        keep_note.unlink()
        nested_dir = val_dir / "video-overview"
        nested_dir.mkdir(parents=True)
        (nested_dir / "frame-01.png").write_bytes(b"png")
        (nested_dir / "inspection.json").write_text("{}", encoding="utf-8")
        cli = subprocess.run(
            [sys.executable, "-B", str(SCRIPT), "clean-validation", "--dir", str(val_dir)],
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(cli.returncode, 0, cli.stderr)
        cleaned = json.loads(cli.stdout)
        self.assertEqual(
            cleaned["removed"],
            ["contact-sheet.png", "video-overview/frame-01.png", "video-overview/inspection.json"],
        )
        self.assertFalse(val_dir.exists())
        self.assertFalse((self.root / ".tmp").exists())

        src_validation = self.root / "src" / "validation"
        src_validation.mkdir(parents=True)
        (src_validation / "schema.json").write_text('{"type":"object"}', encoding="utf-8")
        assets_dir = self.root / "assets"
        assets_dir.mkdir(parents=True)
        repo_like = self.root / "tmp" / "repo-validation"
        (repo_like / ".git").mkdir(parents=True)
        for unsafe_dir in (
            self.root,
            assets_dir,
            src_validation,
            repo_like,
            Path.home(),
        ):
            with self.subTest(unsafe_dir=str(unsafe_dir)), self.assertRaises(ValueError):
                window_cua.sweep_validation_dir(unsafe_dir)
        self.assertTrue((src_validation / "schema.json").is_file())

    def test_open_path_and_launch_app_use_interactive_desktop_spawner_on_windows(self):
        target_file = self.root / "IronCaravan-setup.exe"
        target_file.write_bytes(b"MZ")
        spawned = []

        def fake_spawn(cmd, cwd=None, show_window=1):
            spawned.append((cmd, cwd, show_window))
            return 4242

        fake_win = {"window_id": 901, "pid": 4242, "app": "explorer", "title": f"{self.root.name} - File Explorer", "bounds": [0, 0, 800, 600], "minimized": False, "focused": False}
        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua, "get_foreground_window", return_value=100),
            patch.object(window_cua, "list_windows", side_effect=[[], [fake_win]]),
            patch.object(window_cua, "_spawn_windows_desktop_process", side_effect=fake_spawn),
        ):
            res_open = window_cua.open_path(str(target_file), select=True, preserve_focus=True)
        self.assertTrue(res_open["select"])
        self.assertEqual(res_open["window"]["window_id"], 901)
        self.assertIn('/select,"', spawned[0][0])
        self.assertEqual(spawned[0][2], 4)

        app_win = {"window_id": 902, "pid": 4242, "app": "IronCaravan-setup", "title": "Iron Caravan", "bounds": [10, 10, 1280, 720], "minimized": False, "focused": False}
        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua, "get_foreground_window", return_value=100),
            patch.object(window_cua, "list_windows", side_effect=[[], [app_win]]),
            patch.object(window_cua, "_spawn_windows_desktop_process", side_effect=fake_spawn),
        ):
            res_app = window_cua.launch_app(str(target_file), args=["--scene", "game"], cwd=str(self.root), wait_window_ms=500, preserve_focus=True)
        self.assertEqual(res_app["pid"], 4242)
        self.assertEqual(res_app["window"]["window_id"], 902)
        self.assertEqual(spawned[1][1], str(self.root.resolve()))

        norm = window_cua._normalize_cli_argv(["inspect-window", "--app", "game.exe", "--arg", "--save", "--arg", "slot.json"])
        self.assertEqual(norm, ["inspect-window", "--app", "game.exe", "--arg=--save", "--arg=slot.json"])

        import io as _io
        closed_calls = []
        buf = _io.StringIO()
        with (
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua, "launch_app", return_value={"app": str(target_file), "pid": 4242, "window": app_win, "focus_preserved": True}) as launch_mock,
            patch.object(window_cua, "execute_batch", return_value={"window_id": 902, "executed_actions": 1, "total_actions": 1, "aborted_on_user_input": False, "focus_preserved": True, "capture_after": None}) as batch_mock,
            patch.object(window_cua, "close_app", side_effect=lambda pid=0, window_id=0: closed_calls.append((pid, window_id)) or True),
            patch.object(window_cua.time, "sleep"),
            patch("sys.stdout", buf),
        ):
            window_cua.main(["batch-act", "--sweep-dir", str(self.root / ".tmp" / "validation"), "--app", str(target_file), "--arg", "--save", "--arg", "test.json", "--startup-wait-ms", "10", "--close-after", "--actions-json", '[{"type":"click","x":100,"y":200}]'])
        launch_mock.assert_called_once_with(str(target_file), args=["--save", "test.json"], cwd=None, wait_window_ms=5000, preserve_focus=False)
        batch_mock.assert_called_once()
        self.assertEqual(batch_mock.call_args.kwargs.get("sweep_dir"), self.root / ".tmp" / "validation")
        self.assertEqual(closed_calls, [(4242, 902)])
        cli_out = json.loads(buf.getvalue())
        self.assertTrue(cli_out.get("closed_after"))
        self.assertEqual(cli_out["launched_app"]["pid"], 4242)

    @unittest.skipUnless(window_cua.current_platform() == "windows", "Windows live API check")
    def test_windows_live_window_enumeration_background_capture_and_batch_actions(self):
        window_cua.attach_interactive_desktop()
        user32 = ctypes.windll.user32
        ws_popup = 0x80000000
        ws_visible = 0x10000000
        ws_child = 0x40000000
        hwnd = user32.CreateWindowExW(0, "STATIC", "CUA_LIVE_TEST_WINDOW", ws_popup | ws_visible, 25, 35, 180, 100, None, None, None, None)
        edit_hwnd = user32.CreateWindowExW(0, "Edit", "", ws_child | ws_visible, 10, 10, 140, 24, hwnd, ctypes.wintypes.HMENU(101), None, None)
        self.assertTrue(hwnd)
        self.assertTrue(edit_hwnd)
        try:
            windows = window_cua.list_windows()
            matched = [item for item in windows if item["window_id"] == int(hwnd)]
            self.assertEqual(len(matched), 1)
            self.assertEqual(matched[0]["title"], "CUA_LIVE_TEST_WINDOW")
            self.assertTrue(matched[0].get("app"))
            self.assertEqual(matched[0]["bounds"], [25, 35, 180, 100])
            elems = window_cua.extract_window_elements(int(hwnd), cache_dir=self.root)
            self.assertGreaterEqual(len(elems), 1)
            window_cua.save_window_snapshot(int(hwnd), {"window_id": int(hwnd), "elements": elems}, cache_dir=self.root)
            orig_clip = window_cua._read_clipboard_text()
            try:
                self.assertTrue(window_cua._write_clipboard_text("CUA_PRIOR_CLIP"))
                self.assertEqual(window_cua._read_clipboard_text(), "CUA_PRIOR_CLIP")
                window_cua.dispatch_window_action(int(hwnd), {"type": "set_value", "element": 1, "value": "hello_win"}, cache_dir=self.root)
                edit_buf = ctypes.create_unicode_buffer(64)
                user32.GetWindowTextW(edit_hwnd, edit_buf, 64)
                self.assertEqual(edit_buf.value, "hello_win")
                title_buf = ctypes.create_unicode_buffer(64)
                user32.GetWindowTextW(hwnd, title_buf, 64)
                self.assertEqual(title_buf.value, "CUA_LIVE_TEST_WINDOW")
            finally:
                if orig_clip is not None:
                    window_cua._write_clipboard_text(orig_clip)
            capture_path = self.root / "live-window.png"
            mp4_path = self.root / "live-demo.mp4"
            sheet_path = self.root / "live-contact-sheet.png"
            batch_result = window_cua.execute_batch(
                int(hwnd),
                [{"type": "click", "x": 40, "y": 50}, {"type": "text", "value": "abc"}, {"type": "key", "code": 13}],
                mode="background",
                capture_after=capture_path,
                record_mp4=mp4_path,
                fps=15,
                contact_sheet=sheet_path,
            )
            self.assertEqual(batch_result["executed_actions"], 3)
            self.assertTrue(batch_result["focus_preserved"])
            self.assertTrue(capture_path.is_file())
            self.assertTrue(mp4_path.is_file())
            self.assertGreater(mp4_path.stat().st_size, 256)
            self.assertTrue(sheet_path.is_file())
            self.assertEqual(batch_result["contact_sheet"]["frames"], 4)
            with Image.open(capture_path) as captured:
                self.assertEqual(captured.size, (180, 100))
        finally:
            user32.DestroyWindow(ctypes.wintypes.HWND(int(hwnd)))
        cli = subprocess.run([sys.executable, "-B", str(SCRIPT), "idle-ms"], capture_output=True, text=True, timeout=10)
        self.assertEqual(cli.returncode, 0, cli.stderr)
        payload = json.loads(cli.stdout)
        self.assertEqual(payload["os"], "windows")
        self.assertGreaterEqual(payload["idle_ms"], 0)

    @unittest.skipUnless(window_cua.current_platform() == "macos", "macOS live API check")
    def test_macos_live_window_enumeration_and_idle_ms(self):
        windows = window_cua.list_windows()
        self.assertIsInstance(windows, list)
        for item in windows[:3]:
            self.assertGreater(item["window_id"], 0)
            self.assertGreater(item["pid"], 0)
            self.assertEqual(len(item["bounds"]), 4)
            self.assertFalse(window_cua._is_ignored_window_owner(item.get("title", "")))
        cli = subprocess.run([sys.executable, "-B", str(SCRIPT), "idle-ms"], capture_output=True, text=True, timeout=10)
        self.assertEqual(cli.returncode, 0, cli.stderr)
        payload = json.loads(cli.stdout)
        self.assertEqual(payload["os"], "macos")
        self.assertGreaterEqual(payload["idle_ms"], 0)

    def test_close_app_stops_after_wm_close_and_protects_explorer_and_shared_pids(self):
        terminated = []

        class FakeCloseUser32:
            def __init__(self, closes_on_wm_close: bool):
                self.closes_on_wm_close = closes_on_wm_close
                self.alive = True
                self.posted = []

            def IsWindow(self, _hwnd):
                return self.alive

            def PostMessageW(self, hwnd, msg, _wp, _lp):
                self.posted.append((int(getattr(hwnd, "value", hwnd) or 0), int(msg)))
                if int(msg) == 0x0010 and self.closes_on_wm_close:
                    self.alive = False
                return True

        class FakeKernel32:
            def OpenProcess(self, _access, _inherit, pid):
                return int(pid)

            def TerminateProcess(self, hproc, _code):
                terminated.append(int(hproc))
                return True

            def CloseHandle(self, _hproc):
                return True

        u32_clean = FakeCloseUser32(closes_on_wm_close=True)
        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua.time, "sleep"),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = u32_clean
            wdll.kernel32 = FakeKernel32()
            self.assertTrue(window_cua.close_app(pid=5050, window_id=900))
        self.assertEqual(terminated, [])

        u32_hung = FakeCloseUser32(closes_on_wm_close=False)
        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua.time, "sleep"),
            patch.object(window_cua, "_windows_process_app_name", return_value="explorer"),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = u32_hung
            wdll.kernel32 = FakeKernel32()
            self.assertFalse(window_cua.close_app(pid=1111, window_id=901))
        self.assertEqual(terminated, [])

        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua.time, "sleep"),
            patch.object(window_cua, "_windows_process_app_name", return_value="msedge"),
            patch.object(window_cua, "list_windows", return_value=[{"window_id": 902, "pid": 2222}, {"window_id": 999, "pid": 2222}]),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = u32_hung
            wdll.kernel32 = FakeKernel32()
            self.assertFalse(window_cua.close_app(pid=2222, window_id=902))
        self.assertEqual(terminated, [])

        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua.time, "sleep"),
            patch.object(window_cua, "_windows_process_app_name", return_value="IronCaravan"),
            patch.object(window_cua, "list_windows", return_value=[{"window_id": 903, "pid": 3333}]),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = u32_hung
            wdll.kernel32 = FakeKernel32()
            self.assertTrue(window_cua.close_app(pid=3333, window_id=903))
        self.assertEqual(terminated, [3333])

    def test_select_file_windows_rejects_unrelated_pid_dialogs(self):
        sample_pdf = self.root / "doc.pdf"
        sample_pdf.write_bytes(b"%PDF")

        class FakeDialogUser32:
            def __init__(self, dialog_pid: int, owner_hwnd: int):
                self.dialog_pid = dialog_pid
                self.owner_hwnd = owner_hwnd

            def IsWindow(self, _hwnd):
                return True

            def GetAncestor(self, hwnd, _flags):
                return int(getattr(hwnd, "value", hwnd) or 0)

            def GetWindowThreadProcessId(self, hwnd, pid_ptr):
                wid = int(getattr(hwnd, "value", hwnd) or 0)
                val = 1000 if wid == 50 else self.dialog_pid
                ctypes.cast(pid_ptr, ctypes.POINTER(ctypes.wintypes.DWORD)).contents.value = val
                return 1

            def EnumWindows(self, cb, _lparam):
                cb(ctypes.wintypes.HWND(700), 0)
                return True

            def IsWindowVisible(self, _hwnd):
                return True

            def GetClassNameW(self, hwnd, buf, _max_len):
                wid = int(getattr(hwnd, "value", hwnd) or 0)
                buf.value = "#32770" if wid == 700 else "Edit"
                return len(buf.value)

            def GetWindow(self, _hwnd, cmd):
                return self.owner_hwnd if cmd == window_cua.GW_OWNER else 0

            def GetDlgItem(self, _hwnd, item_id):
                return 1148 if item_id == 1148 else (1 if item_id == 1 else 0)

            def SendMessageW(self, *_args):
                return 0

            def GetDlgCtrlID(self, _hwnd):
                return 1148

            def GetParent(self, _hwnd):
                return 700

            def PostMessageW(self, *_args):
                return True

        with (
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua.time, "sleep"),
            patch.object(window_cua.time, "monotonic", side_effect=[0.0, 1.0, 4.0]),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = FakeDialogUser32(dialog_pid=9999, owner_hwnd=888)
            with self.assertRaises(ValueError):
                window_cua._select_file_windows(50, str(sample_pdf))

        with (
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua.time, "sleep"),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = FakeDialogUser32(dialog_pid=9999, owner_hwnd=50)
            matched = window_cua._select_file_windows(50, str(sample_pdf))
        self.assertEqual(matched["dialog_window_id"], 700)

        # Ensure Edit inside ComboBoxEx32 (1148) wins over an earlier SearchEditBox Edit in dialog enumeration
        class FakeModernDialogUser32(FakeDialogUser32):
            def GetDlgItem(self, _hwnd, item_id):
                return 801 if item_id == 1148 else (802 if item_id == 1 else 0)

            def EnumChildWindows(self, parent_hwnd, cb, _lparam):
                pid = int(getattr(parent_hwnd, "value", parent_hwnd) or 0)
                if pid == 801:
                    cb(ctypes.wintypes.HWND(805), 0)  # real Edit inside ComboBoxEx32 (1148)
                else:
                    cb(ctypes.wintypes.HWND(803), 0)  # unrelated SearchEditBox Edit first
                    cb(ctypes.wintypes.HWND(805), 0)
                    cb(ctypes.wintypes.HWND(802), 0)
                return True

            def GetClassNameW(self, hwnd, buf, _max_len):
                wid = int(getattr(hwnd, "value", hwnd) or 0)
                cls_map = {700: "#32770", 801: "ComboBoxEx32", 802: "Button", 803: "Edit", 805: "Edit"}
                buf.value = cls_map.get(wid, "")
                return len(buf.value)

            def GetDlgCtrlID(self, hwnd):
                wid = int(getattr(hwnd, "value", hwnd) or 0)
                return {801: 1148, 802: 1, 803: 9999, 805: 1001}.get(wid, 0)

        with (
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua.time, "sleep"),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = FakeModernDialogUser32(dialog_pid=1000, owner_hwnd=50)
            modern = window_cua._select_file_windows(50, str(sample_pdf))
        self.assertEqual(modern["edit_hwnd"], 805)
        self.assertEqual(modern["ok_hwnd"], 802)

        # Stuck #32770 modal dialog after timeout must be dismissed (IDCANCEL + WM_CLOSE) so the browser is never left modal-locked
        stuck_posts = []

        class FakeStuckDialogUser32(FakeModernDialogUser32):
            def PostMessageW(self, hwnd, msg, wp, lp):
                stuck_posts.append((int(getattr(hwnd, "value", hwnd) or 0), int(msg), int(wp), int(getattr(lp, "value", lp) or 0)))
                return True

        with (
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua.time, "sleep"),
            patch.object(window_cua.time, "monotonic", side_effect=[0.0, 0.0, 0.2, 0.2, 0.6, 0.6, 2.0]),
            patch.object(window_cua.ctypes, "WinDLL", FakeStuckDialogUser32, create=True),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = FakeStuckDialogUser32(dialog_pid=1000, owner_hwnd=50)
            stuck_res = window_cua._select_file_windows(50, str(sample_pdf))
        self.assertFalse(stuck_res["dialog_closed"])
        self.assertTrue(stuck_res["orphaned_dialog_dismissed"])
        self.assertIn((700, window_cua.WM_COMMAND, 2, 0), stuck_posts)
        self.assertIn((700, window_cua.WM_CLOSE, 0, 0), stuck_posts)

    def test_windows_dwm_bounds_mousewheel_screen_coords_drag_button_click_and_unknown_keys(self):
        posted = []

        class FakeWin32Surface:
            def IsWindow(self, _hwnd):
                return True

            def IsWindowVisible(self, _hwnd):
                return True

            def IsIconic(self, _hwnd):
                return False

            def GetWindowRect(self, hwnd, rect_ptr):
                wid = int(getattr(hwnd, "value", hwnd) or 0)
                r = ctypes.cast(rect_ptr, ctypes.POINTER(window_cua.RECT)).contents
                if wid == 300:
                    r.left, r.top, r.right, r.bottom = 93, 100, 1387, 827
                else:
                    r.left, r.top, r.right, r.bottom = 120, 140, 220, 180
                return True

            def EnumChildWindows(self, _hwnd, cb, _lp):
                cb(ctypes.wintypes.HWND(301), 0)
                return True

            def ScreenToClient(self, hwnd, pt_ptr):
                wid = int(getattr(hwnd, "value", hwnd) or 0)
                pt = ctypes.cast(pt_ptr, ctypes.POINTER(window_cua.POINT)).contents
                if wid == 301:
                    pt.x -= 120
                    pt.y -= 140
                else:
                    pt.x -= 100
                    pt.y -= 100
                return True

            def GetClassNameW(self, hwnd, buf, _max_len):
                wid = int(getattr(hwnd, "value", hwnd) or 0)
                buf.value = "Button" if wid == 301 else "SDL_app"
                return len(buf.value)

            def PostMessageW(self, hwnd, msg, wp, lp):
                posted.append((int(getattr(hwnd, "value", hwnd) or 0), int(msg), int(wp), int(lp)))
                return True

            def SendMessageW(self, hwnd, msg, wp, lp):
                posted.append((int(getattr(hwnd, "value", hwnd) or 0), int(msg), int(wp), int(lp)))
                return 0

        class FakeDwmapi:
            def DwmGetWindowAttribute(self, _hwnd, attr, out_ptr, _cb):
                if int(attr) == window_cua.DWMWA_EXTENDED_FRAME_BOUNDS:
                    r = ctypes.cast(out_ptr, ctypes.POINTER(window_cua.RECT)).contents
                    r.left, r.top, r.right, r.bottom = 100, 100, 1380, 820
                    return 0
                return -1

        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = FakeWin32Surface()
            wdll.dwmapi = FakeDwmapi()
            vis = window_cua._windows_visible_rect(wdll.user32, ctypes.wintypes.HWND(300))
            self.assertEqual(vis[:4], (100, 100, 1280, 720))
            self.assertEqual(vis[4:6], (7, 0))

            window_cua.dispatch_window_action(300, {"type": "click", "x": 40, "y": 55, "button": "left"})
            self.assertIn((301, window_cua.BM_CLICK, 0, 0), posted)

            posted.clear()
            window_cua.dispatch_window_action(300, {"type": "scroll", "x": 500, "y": 300, "delta": -120})
            wheel_msgs = [m for m in posted if m[1] == window_cua.WM_MOUSEWHEEL]
            self.assertEqual(len(wheel_msgs), 1)
            self.assertEqual(wheel_msgs[0][3], window_cua.pack_lparam(600, 400))

            posted.clear()
            window_cua.dispatch_window_action(300, {"type": "drag", "from_x": 400, "from_y": 300, "to_x": 500, "to_y": 300, "steps": 4})
            drag_types = [m[1] for m in posted]
            self.assertIn(window_cua.WM_LBUTTONDOWN, drag_types)
            self.assertIn(window_cua.WM_LBUTTONUP, drag_types)
            self.assertGreaterEqual(drag_types.count(window_cua.WM_MOUSEMOVE), 5)

            with self.assertRaises(ValueError):
                window_cua.dispatch_window_action(300, {"type": "key", "key": "NonExistentKeyName"})

        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=77),
        ):
            with self.assertRaises(ValueError):
                window_cua.dispatch_window_action(77, {"type": "key", "key": "NonExistentMacKey"})

    def test_scout_sheet_actions_file_sweep_exclusion_roi_telemetry_and_isolated_browser(self):
        val_dir = self.root / ".tmp" / "validation"
        val_dir.mkdir(parents=True)
        actions_path = val_dir / "scout.json"
        stale_mp4 = val_dir / "old.mp4"
        actions_path.write_bytes(b"\xef\xbb\xbf" + b'[{"type":"click","x":50,"y":60}]')
        stale_mp4.write_bytes(b"old")

        def fake_capture(_wid, out_path):
            dest = window_cua.prepare_output_file(out_path)
            Image.new("RGBA", (320, 180), (40, 45, 50, 255)).save(dest, format="PNG")
            return {"window_id": 42, "output": str(dest), "size": [320, 180], "focus_preserved": True}

        scout_out = val_dir / "scout-sheet.png"
        loaded_actions = window_cua.load_actions_from_cli(None, actions_path)
        with (
            patch.object(window_cua, "get_foreground_window", return_value=10),
            patch.object(window_cua, "capture_window", side_effect=fake_capture),
            patch.object(window_cua, "extract_window_elements", return_value=[]),
            patch.object(window_cua, "dispatch_window_action"),
        ):
            res_scout = window_cua.inspect_window(
                42,
                output_path=scout_out,
                actions=loaded_actions,
                sweep_dir=val_dir,
                exclude_sweep_paths=[actions_path],
            )
        self.assertTrue(actions_path.is_file())
        self.assertFalse(stale_mp4.exists())
        self.assertEqual(res_scout["capture"]["scout_frames"], 2)
        self.assertTrue(res_scout["capture"]["coordinate_grid"])
        with Image.open(scout_out) as sheet_img:
            self.assertGreaterEqual(sheet_img.width, 1920)

        img_a = Image.new("RGBA", (400, 300), (20, 20, 20, 255))
        img_b = img_a.copy()
        for x in range(0, 400):
            for y in range(0, 60):
                img_b.putpixel((x, y), (220, 180, 90, 255))
        frame_pct, roi_pct = window_cua._compute_frame_and_roi_diff_pct(img_a, img_b, (150, 150, 300, 270))
        self.assertGreater(frame_pct, 10.0)
        self.assertEqual(roi_pct, 0.0)

        focus_seq = []
        with (
            patch.object(window_cua, "get_foreground_window", return_value=500),
            patch.object(window_cua, "get_cursor_pos", return_value=(100, 100)),
            patch.object(window_cua, "get_idle_ms", return_value=3000),
            patch.object(window_cua, "_get_physical_keyboard_idle_ms", return_value=3000),
            patch.object(window_cua, "restore_foreground_window", side_effect=lambda w: focus_seq.append(w)),
            patch.object(window_cua, "set_cursor_pos"),
            patch.object(window_cua, "dispatch_window_action"),
        ):
            window_cua.execute_batch(
                777,
                [{"type": "key", "code": 13}, {"type": "wait_ms", "ms": 300}, {"type": "key", "code": 27}],
                mode="foreground-burst",
                min_idle_ms=1000,
            )
        self.assertEqual(focus_seq, [777, 500, 777, 500])

        rec_focus_seq = []
        rec_focus_mp4 = self.root / "sustained-focus.mp4"
        with (
            patch.object(window_cua, "get_foreground_window", return_value=500),
            patch.object(window_cua, "get_cursor_pos", return_value=(100, 100)),
            patch.object(window_cua, "get_idle_ms", return_value=3000),
            patch.object(window_cua, "_get_physical_keyboard_idle_ms", return_value=3000),
            patch.object(window_cua, "restore_foreground_window", side_effect=lambda w: rec_focus_seq.append(w)),
            patch.object(window_cua, "set_cursor_pos"),
            patch.object(window_cua, "dispatch_window_action"),
            patch.object(window_cua, "_capture_window_image", return_value=Image.new("RGBA", (160, 120), (30, 40, 50, 255))),
        ):
            window_cua.execute_batch(
                777,
                [{"type": "key", "code": 13}, {"type": "wait_ms", "ms": 300}, {"type": "key", "code": 27}],
                mode="foreground-burst",
                min_idle_ms=1000,
                record_mp4=rec_focus_mp4 if (window_cua.find_media_tool("ffmpeg") or window_cua.current_platform() == "windows") else None,
            )
        if rec_focus_mp4.exists():
            self.assertEqual(rec_focus_seq, [777, 500])

        spawned_cmds = []
        browser_win = {"window_id": 810, "pid": 6161, "app": "msedge", "title": "About Blank", "bounds": [0, 0, 900, 700], "minimized": False, "focused": False}
        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua, "get_foreground_window", return_value=100),
            patch.object(window_cua, "list_windows", side_effect=[[], [browser_win]]),
            patch.object(window_cua, "_resolve_windows_browser_executable", return_value="C:/Edge/msedge.exe"),
            patch.object(window_cua, "_spawn_windows_desktop_process", side_effect=lambda cmd, show_window=4: spawned_cmds.append(cmd) or 6161),
            patch.object(window_cua, "snapshot_cache_dir", return_value=self.root),
            patch.object(window_cua.time, "sleep"),
        ):
            bro = window_cua.open_browser_window("msedge", url="https://example.com", isolated=True)
        self.assertTrue(Path(bro["isolated_profile"]).is_dir())
        cmd_sent = spawned_cmds[0]
        self.assertLess(cmd_sent.index("--force-renderer-accessibility"), cmd_sent.index("--new-window"))
        self.assertEqual(cmd_sent[-1], "https://example.com")

        hop_cursors = []
        hop_msgs = []

        class FakeHopUser32:
            def IsWindow(self, _hwnd):
                return True

            def GetWindowRect(self, _hwnd, rect_ptr):
                r = ctypes.cast(rect_ptr, ctypes.POINTER(window_cua.RECT)).contents
                r.left, r.top, r.right, r.bottom = 100, 100, 900, 700
                return True

            def ScreenToClient(self, _hwnd, pt_ptr):
                pt = ctypes.cast(pt_ptr, ctypes.POINTER(window_cua.POINT)).contents
                pt.x -= 100
                pt.y -= 130
                return True

            def PostMessageW(self, _hwnd, msg, wp, lp):
                hop_msgs.append((int(msg), int(wp), int(lp)))
                return True

        with (
            patch.object(window_cua, "current_platform", return_value="windows"),
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua, "get_cursor_pos", side_effect=[(50, 50), (300, 400)]),
            patch.object(window_cua, "set_cursor_pos", side_effect=lambda pos: hop_cursors.append(pos)),
            patch.object(window_cua.time, "sleep"),
            patch.object(window_cua.ctypes, "windll", create=True) as wdll,
        ):
            wdll.user32 = FakeHopUser32()
            ok_hop = window_cua._windows_cursor_micro_hop(42, {"type": "click", "x": 200, "y": 300, "button": "left"})
        self.assertTrue(ok_hop)
        self.assertEqual(hop_cursors, [(300, 400), (50, 50)])
        self.assertIn(window_cua.WM_LBUTTONDOWN, [m[0] for m in hop_msgs])
        self.assertIn(window_cua.WM_LBUTTONUP, [m[0] for m in hop_msgs])

    def test_streaming_ffmpeg_and_media_foundation_wall_clock_mp4_encoding(self):
        self.assertEqual(window_cua.DEFAULT_VIDEO_FPS, 24)
        frames = [
            Image.new("RGBA", (320, 180), (30, 60, 90, 255)),
            Image.new("RGBA", (320, 180), (90, 140, 60, 255)),
            Image.new("RGBA", (320, 180), (180, 70, 50, 255)),
        ]
        timestamps = [0.0, 0.4, 0.9]
        ffmpeg_bin = window_cua.find_media_tool("ffmpeg")
        ffprobe_bin = window_cua.find_media_tool("ffprobe")
        if ffmpeg_bin:
            ff_out = self.root / "stream-ffmpeg.mp4"
            ff_meta = window_cua._encode_mp4_frames(frames, ff_out, fps=24, timestamps_s=timestamps)
            self.assertEqual(ff_meta["encoder"], "ffmpeg_h264")
            self.assertEqual(ff_meta["fps"], 24)
            self.assertGreaterEqual(ff_meta["frames"], 18)
            self.assertTrue(ff_out.is_file())
            if ffprobe_bin:
                probe = json.loads(
                    subprocess.check_output(
                        [ffprobe_bin, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=profile", "-of", "json", str(ff_out)],
                        text=True,
                    )
                )
                self.assertEqual(probe["streams"][0]["profile"], "High")

            cont_out = self.root / "continuous-during-click.mp4"
            cap_counter = [0]

            def animated_capture(_wid):
                cap_counter[0] += 1
                shade = (cap_counter[0] * 17) % 255
                return Image.new("RGBA", (240, 140), (shade, 80, 120, 255))

            def slow_click(_wid, act, **_kw):
                if act["type"] == "click":
                    window_cua.time.sleep(0.24)

            with (
                patch.object(window_cua, "_capture_window_image", side_effect=animated_capture),
                patch.object(window_cua, "dispatch_window_action", side_effect=slow_click),
                patch.object(window_cua, "get_foreground_window", return_value=99),
                patch.object(window_cua, "get_cursor_pos", return_value=(10, 10)),
            ):
                cont_res = window_cua.execute_batch(
                    42,
                    [{"type": "click", "x": 80, "y": 60}],
                    mode="background",
                    record_mp4=cont_out,
                    fps=24,
                )
            self.assertGreaterEqual(cap_counter[0], 4)
            self.assertGreaterEqual(cont_res["record_mp4"]["frames"], 4)
        if window_cua.current_platform() == "windows":
            mf_out = self.root / "stream-mf.mp4"
            with patch.object(window_cua.shutil, "which", return_value=None):
                mf_meta = window_cua._encode_mp4_frames(frames, mf_out, fps=24, timestamps_s=timestamps)
            self.assertEqual(mf_meta["encoder"], "windows_media_foundation_h264")
            self.assertTrue(mf_out.is_file())
            self.assertGreater(mf_out.stat().st_size, 256)
        else:
            no_ff_out = self.root / "stream-no-ffmpeg.mp4"
            with patch.object(window_cua, "find_media_tool", return_value=None), self.assertRaises(ValueError):
                window_cua._encode_mp4_frames(frames, no_ff_out, fps=24, timestamps_s=timestamps)
            self.assertFalse(no_ff_out.exists())

    def test_forgiving_action_envelopes_aliases_and_token_refs(self):
        steps_wrapped = window_cua.parse_actions_arg(
            '{"steps": [{"action": "click", "index": 2}, {"action": "AXScrollToVisible", "element_token": "s00000094:152"}, {"action": "wait", "duration_ms": 300}]}'
        )
        self.assertEqual(steps_wrapped[0], {"type": "click", "element": 2, "button": "left", "double": False})
        self.assertEqual(steps_wrapped[1], {"type": "ax_action", "element": "s00000094:152", "action": "AXScrollToVisible"})
        self.assertEqual(steps_wrapped[2], {"type": "wait_ms", "ms": 300})

        single_obj = window_cua.validate_actions({"type": "set_value", "query": "Book Title", "text": "Novel", "submit": True})
        self.assertEqual(single_obj, [{"type": "set_value", "query": "Book Title", "value": "Novel", "submit": True}])

        ready_step = window_cua.validate_actions([{"type": "wait_ready", "ms": 4000, "query": "Continue", "role": "button"}])
        self.assertEqual(ready_step, [{"type": "wait_ready", "ms": 4000, "query": "Continue", "role": "button"}])

        for bad in ([{"type": "click", "element": "0"}], [{"type": "click", "element": "bad token!"}], [{"type": "wait_ready", "ms": 15000}]):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                window_cua.validate_actions(bad)

    def test_live_query_selector_ranking_polling_and_wait_ready(self):
        cache_dir = self.root / "snapshots"
        page_elems = [
            {"index": 1, "role": "AXLink", "label": "Save", "value": "", "bounds": [10, 700, 40, 20], "center": [30, 710], "enabled": True},
            {"index": 2, "role": "AXButton", "label": "Save as Draft", "value": "", "bounds": [100, 200, 120, 32], "center": [160, 216], "enabled": True},
            {"index": 3, "role": "AXButton", "label": "Save", "value": "", "bounds": [240, 200, 80, 32], "center": [280, 216], "enabled": True, "element_token": "tok-save"},
        ]
        modal_elems = [*page_elems, {"index": 4, "role": "AXButton", "label": "Confirm Upload", "value": "", "bounds": [300, 300, 120, 36], "center": [360, 318], "enabled": True}]

        with patch.object(window_cua, "extract_window_elements", return_value=page_elems):
            picked = window_cua.resolve_element_by_query(42, "Save", role="button", cache_dir=cache_dir)
        self.assertEqual(picked["index"], 3)
        self.assertEqual(picked["element_token"], "tok-save")

        with (
            patch.object(window_cua, "extract_window_elements", side_effect=[page_elems, modal_elems]),
            patch.object(window_cua.time, "sleep"),
        ):
            polled = window_cua.resolve_element_by_query(42, "Confirm Upload", role="button", wait_ms=300, cache_dir=cache_dir)
        self.assertEqual(polled["index"], 4)

        with (
            patch.object(window_cua, "extract_window_elements", side_effect=[page_elems, modal_elems, modal_elems]) as ready_ext,
            patch.object(window_cua.time, "sleep"),
        ):
            ready_res = window_cua.wait_for_window_ready(42, ms=800, query="Confirm Upload", cache_dir=cache_dir)
        self.assertTrue(ready_res["ready"])
        self.assertEqual(ready_res["element_count"], 4)
        self.assertEqual(ready_ext.call_count, 3)

        clicked_calls = []
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=None),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=555),
            patch.object(window_cua, "extract_window_elements", return_value=page_elems),
            patch.object(window_cua, "_perform_macos_native_ax_action", side_effect=lambda pid, wid, elem, kind, **kw: clicked_calls.append((elem["label"], kind, kw.get("action_name"))) or True),
        ):
            meta = window_cua.dispatch_window_action(42, {"type": "click", "query": "Save", "role": "button"}, cache_dir=cache_dir)
        self.assertEqual(meta["center"], [280, 216])
        self.assertEqual(clicked_calls[-1], ("Save", "click", "AXPress"))

    def test_macos_axpress_first_focus_pid_idle_hid_tmp_sweep_and_retina_scale(self):
        cache_dir = self.root / "snapshots"
        idle_calls = []

        class FakeCG:
            def __init__(self):
                def fn(state_id, ev_mask):
                    idle_calls.append((int(state_id), int(ev_mask)))
                    return 2.5

                self.CGEventSourceSecondsSinceLastEventType = fn

        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua.ctypes, "CDLL", return_value=FakeCG()),
        ):
            idle_val = window_cua.get_idle_ms()
        self.assertEqual(idle_val, 2500)
        self.assertEqual(idle_calls, [(1, 0xFFFFFFFF)])

        elements = [{"index": 1, "role": "AXButton", "label": "Next", "value": "", "bounds": [100, 120, 80, 30], "center": [140, 135], "enabled": True}]
        window_cua.save_window_snapshot(42, {"window_id": 42, "elements": elements}, cache_dir=cache_dir)
        call_seq = []
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=None),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=555),
            patch.object(window_cua, "_perform_macos_native_ax_action", side_effect=lambda pid, wid, el, kind, **kw: call_seq.append((kind, kw.get("action_name"))) or True),
            patch.object(window_cua.subprocess, "run") as sub_mock,
        ):
            window_cua.dispatch_window_action(42, {"type": "click", "element": 1, "button": "left", "double": False}, cache_dir=cache_dir)
            window_cua.dispatch_window_action(42, {"type": "ax_action", "element": 1, "action": "AXScrollToVisible"}, cache_dir=cache_dir)
        self.assertEqual(call_seq, [("click", "AXPress"), ("ax_action", "AXScrollToVisible")])
        sub_mock.assert_not_called()

        fg_seq = iter([51234, 82387, 51234, 51234])
        restored = []
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=82387),
            patch.object(window_cua, "get_foreground_window", side_effect=lambda: next(fg_seq)),
            patch.object(window_cua, "get_cursor_pos", return_value=(10, 10)),
            patch.object(window_cua, "dispatch_window_action"),
            patch.object(window_cua, "restore_foreground_window", side_effect=lambda w: restored.append(w)),
        ):
            focus_res = window_cua.execute_batch(99402, [{"type": "click", "x": 10, "y": 10}], mode="background")
        self.assertEqual(restored, [51234])
        self.assertTrue(focus_res["focus_preserved"])

        if sys.platform == "darwin":
            mac_tmp_val = Path(f"/tmp/cua-unit-{window_cua.os.getpid()}-validation")
            try:
                swept = window_cua.sweep_validation_dir(mac_tmp_val, create=True)
                self.assertTrue(Path(swept["directory"]).is_dir())
            finally:
                window_cua.sweep_validation_dir(mac_tmp_val, create=False, remove_empty_dir=True)

        bad_target = self.root / "real-tmp-target"
        bad_target.mkdir()
        symlink_tmp = self.root / ".tmp"
        try:
            symlink_tmp.symlink_to(bad_target)
            with self.assertRaises(ValueError):
                window_cua.sweep_validation_dir(symlink_tmp / "validation")
        except (OSError, NotImplementedError):
            pass

        retina_out = self.root / "retina-som.png"

        def fake_retina_capture(wid, out_path):
            dest = window_cua.prepare_output_file(out_path)
            Image.new("RGBA", (200, 120), (20, 20, 20, 255)).save(dest, format="PNG")
            return {"window_id": wid, "output": str(dest), "size": [200, 120], "focus_preserved": True}

        retina_elems = [{"index": 1, "role": "AXButton", "label": "Ok", "value": "", "bounds": [30, 20, 40, 20], "center": [50, 30], "enabled": True}]
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "list_windows", return_value=[{"window_id": 42, "pid": 555, "bounds": [0, 0, 100, 60]}]),
            patch.object(window_cua, "get_foreground_window", return_value=10),
            patch.object(window_cua, "capture_window", side_effect=fake_retina_capture),
            patch.object(window_cua, "extract_window_elements", return_value=retina_elems),
        ):
            window_cua.inspect_window(42, output_path=retina_out, mode="som", cache_dir=cache_dir)
        with Image.open(retina_out) as r_img:
            self.assertEqual(r_img.getpixel((60, 40))[:3], (255, 59, 48))

    def test_batch_inspect_after_stop_on_unchanged_and_compact_cli_output(self):
        cache_dir = self.root / "snapshots"
        static_frame = Image.new("RGBA", (240, 160), (40, 40, 40, 255))
        dispatched = []
        post_elems = [
            {"index": i, "role": "AXButton", "label": f"Action Button {i}", "value": "", "bounds": [10, i * 10, 80, 20], "center": [50, i * 10 + 10], "enabled": True, "element_token": f"s00000010:{i}", "runtime_id": f"42.1.{i}"}
            for i in range(1, 41)
        ]

        with (
            patch.object(window_cua, "get_foreground_window", return_value=10),
            patch.object(window_cua, "get_cursor_pos", return_value=(10, 10)),
            patch.object(window_cua, "_capture_window_image", return_value=static_frame),
            patch.object(window_cua, "dispatch_window_action", side_effect=lambda wid, act, **kw: dispatched.append(act["type"])),
            patch.object(window_cua, "extract_window_elements", return_value=post_elems[:3]),
        ):
            res = window_cua.execute_batch(
                42,
                [{"type": "click", "x": 50, "y": 50}, {"type": "click", "x": 80, "y": 80}],
                mode="background",
                cache_dir=cache_dir,
                stop_on_unchanged=True,
                inspect_after=True,
            )
        self.assertEqual(res["executed_actions"], 1)
        self.assertEqual(res["stopped_on_unchanged_step"], 1)
        self.assertEqual(len(dispatched), 1)
        self.assertEqual(res["inspect_after"]["element_count"], 3)

        import io as _io
        buf_compact = _io.StringIO()
        buf_full = _io.StringIO()
        prev_sample = [dict(e, value="old") if e["index"] == 1 else e for e in post_elems[:5]]
        fake_insp = {
            "window_id": 42,
            "mode": "ax",
            "element_count": len(post_elems),
            "elements": post_elems,
            "diff": window_cua.compute_element_diff(prev_sample, post_elems),
            "capture": None,
            "focus_preserved": True,
        }
        with (
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua, "inspect_window", return_value=fake_insp),
            patch("sys.stdout", buf_compact),
        ):
            window_cua.main(["inspect-window", "--window-id", "42", "--mode", "ax"])
        compact_text = buf_compact.getvalue().strip()
        self.assertLess(len(compact_text), 4000)
        compact_json = json.loads(compact_text)
        self.assertNotIn("element_token", compact_json["elements"][0])
        self.assertEqual(compact_json["diff"]["changed_count"], 1)
        self.assertEqual(compact_json["diff"]["added_count"], 35)

        with (
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua, "inspect_window", return_value=fake_insp),
            patch("sys.stdout", buf_full),
        ):
            window_cua.main(["inspect-window", "--window-id", "42", "--mode", "ax", "--format", "full"])
        full_json = json.loads(buf_full.getvalue().strip())
        self.assertEqual(full_json["elements"][0]["element_token"], "s00000010:1")
        self.assertIsInstance(full_json["diff"]["added"], list)

    def test_macos_background_never_calls_osascript_or_micro_hop_or_move_cursor(self):
        cache_dir = self.root / "mac_bg_cache"
        cache_dir.mkdir()
        elem = {
            "index": 1,
            "role": "AXTextField",
            "label": "Book Title",
            "value": "",
            "bounds": [20, 40, 200, 30],
            "center": [120, 55],
            "enabled": True,
            "in_web_content": True,
            "element_token": "s00000010:1",
        }
        window_cua.save_window_snapshot(42, {"window_id": 42, "elements": [elem]}, cache_dir=cache_dir)

        osascript_calls = []
        pid_text_calls = []
        pid_key_calls = []
        pid_click_calls = []
        pid_scroll_calls = []

        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=None),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=777),
            patch.object(window_cua, "_window_origin", return_value=(100, 200)),
            patch.object(window_cua, "_perform_macos_native_ax_action", return_value=False),
            patch.object(window_cua, "_macos_ax_hit_test_press", return_value=False),
            patch.object(window_cua, "_post_macos_text_to_pid", side_effect=lambda p, t: pid_text_calls.append((p, t)) or True),
            patch.object(window_cua, "_post_macos_key_to_pid", side_effect=lambda p, k, m=None: pid_key_calls.append((p, k, m)) or True),
            patch.object(window_cua, "_dispatch_macos_click", side_effect=lambda *a, **kw: pid_click_calls.append((a, kw)) or True),
            patch.object(window_cua, "_dispatch_macos_scroll", side_effect=lambda *a, **kw: pid_scroll_calls.append((a, kw)) or True),
            patch.object(window_cua.subprocess, "run", side_effect=lambda *a, **kw: osascript_calls.append(a)),
        ):
            # Fallback set_value, text, key, click, scroll use CoreGraphics/AX helpers and NEVER osascript
            window_cua.dispatch_window_action(42, {"type": "set_value", "element": 1, "value": "Hello"}, cache_dir=cache_dir)
            window_cua.dispatch_window_action(42, {"type": "text", "value": "World"}, cache_dir=cache_dir)
            window_cua.dispatch_window_action(42, {"type": "key", "key": "cmd+a"}, cache_dir=cache_dir)
            window_cua.dispatch_window_action(42, {"type": "click", "x": 15, "y": 25}, cache_dir=cache_dir)
            window_cua.dispatch_window_action(42, {"type": "scroll", "x": 300, "y": 400, "delta": -900}, cache_dir=cache_dir)
            self.assertEqual(osascript_calls, [])
            self.assertEqual(pid_text_calls, [(777, "Hello"), (777, "World")])
            self.assertEqual(pid_key_calls, [(777, 0, ["cmd"])])
            self.assertEqual(pid_click_calls[-1][1].get("pid"), 777)
            self.assertEqual(pid_scroll_calls[-1][1].get("pid"), 777)

        # Background execute_batch on macOS never triggers _macos_cursor_micro_hop or captures frames when not requested
        static_frame = Image.new("RGB", (100, 100), "white")
        cap_calls = []
        hop_calls = []
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "get_foreground_window", return_value=10),
            patch.object(window_cua, "_window_focus_id", return_value=777),
            patch.object(window_cua, "get_cursor_pos", return_value=(10, 10)),
            patch.object(window_cua, "_capture_window_image", side_effect=lambda wid: cap_calls.append(wid) or static_frame),
            patch.object(window_cua, "_macos_cursor_micro_hop", side_effect=lambda *a, **kw: hop_calls.append(a) or True),
            patch.object(window_cua, "dispatch_window_action", return_value={}),
        ):
            res = window_cua.execute_batch(
                42,
                [{"type": "scroll", "x": 300, "y": 400, "delta": -500}, {"type": "click", "x": 50, "y": 50}],
                mode="background",
                cache_dir=cache_dir,
            )
        self.assertEqual(res["executed_actions"], 2)
        self.assertEqual(cap_calls, [])
        self.assertEqual(hop_calls, [])

    def test_macos_field_91_92_and_ax_hit_test_priority(self):
        field_calls = []
        posted_pids = []

        class FakeCG:
            def __init__(self):
                def _set_field(_ev, field, val):
                    field_calls.append((int(field), int(val)))

                def _post_pid(pid, _ev):
                    posted_pids.append(int(pid))

                def _post_global(_tap, _ev):
                    posted_pids.append(-1)

                self.CGEventSetIntegerValueField = _set_field
                self.CGEventPostToPid = _post_pid
                self.CGEventPost = _post_global

        window_cua._post_cg_mouse_event(FakeCG(), 4321, 999, window_id=888111)
        self.assertIn((91, 888111), field_calls)
        self.assertIn((92, 888111), field_calls)
        self.assertEqual(posted_pids, [4321])

        hit_calls = []
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=None),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=555),
            patch.object(window_cua, "_window_origin", return_value=(100, 200)),
            patch.object(window_cua, "_macos_ax_hit_test_press", side_effect=lambda p, x, y: hit_calls.append((p, x, y)) or True),
            patch.object(window_cua, "_dispatch_macos_click") as raw_click,
        ):
            window_cua.dispatch_window_action(42, {"type": "click", "x": 15, "y": 25})
        self.assertEqual(hit_calls, [(555, 115, 225)])
        raw_click.assert_not_called()

        drag_calls = []
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=None),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=555),
            patch.object(window_cua, "_window_origin", return_value=(10, 20)),
            patch.object(window_cua, "_dispatch_macos_drag", side_effect=lambda *a, **kw: drag_calls.append((a, kw))),
        ):
            window_cua.dispatch_window_action(888, {"type": "drag", "from_x": 5, "from_y": 6, "to_x": 50, "to_y": 60})
        self.assertEqual(drag_calls[0][1].get("pid"), 555)
        self.assertEqual(drag_calls[0][1].get("window_id"), 888)

    def test_macos_event_timestamp_stamps_uptime_nanoseconds(self):
        ts_calls = []

        class FakeStampCG:
            def __init__(self):
                self.CGEventSetTimestamp = lambda ev, ts: ts_calls.append((ev, ts))
                self.CGEventPostToPid = lambda pid, ev: None
                self.CGEventPost = lambda tap, ev: None

        cg = FakeStampCG()
        window_cua._post_cg_mouse_event(cg, 1234, 777, window_id=0)
        self.assertEqual(len(ts_calls), 1)
        self.assertEqual(ts_calls[0][0], 777)
        self.assertGreater(ts_calls[0][1], 0)
        if sys.platform == "darwin" and hasattr(time, "CLOCK_UPTIME_RAW"):
            now_ns = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
            self.assertLess(abs(now_ns - ts_calls[0][1]), 500_000_000)

    def test_key_action_accepts_value_alias_and_underscore_key_names(self):
        validated = window_cua.validate_actions(
            [
                {"type": "key", "value": "cmd+a"},
                {"type": "key", "value": "page_down"},
                {"type": "key", "key": "page_up"},
                {"type": "key", "key": "forward_delete"},
            ]
        )
        self.assertEqual([a["key"] for a in validated], ["cmd+a", "page_down", "page_up", "forward_delete"])
        self.assertEqual(window_cua._parse_key_chord("page_down"), ([], "pagedown"))
        self.assertEqual(window_cua._parse_key_chord("cmd+page_up"), (["cmd"], "pageup"))
        self.assertEqual(window_cua._parse_key_chord("forward_delete"), ([], "delete"))
        for tok in ("pagedown", "pageup", "delete"):
            self.assertIn(tok, window_cua.NAMED_KEY_CODES_MACOS)
            self.assertIn(tok, window_cua.NAMED_KEY_CODES_WINDOWS)

    def test_macos_ax_children_stops_at_first_nonempty_attr(self):
        queried = []
        released = []

        class FakeCF:
            def CFGetTypeID(self, ref):
                return 7

            def CFArrayGetCount(self, ref):
                return len(ref)

            def CFArrayGetValueAtIndex(self, ref, idx):
                return ref[idx]

            def CFRetain(self, ptr):
                return ptr

            def CFRelease(self, ref):
                released.append(ref)

        def copy_attr(_node, attr):
            queried.append(attr)
            if attr == "AXChildren":
                return [101, 102]
            if attr == "AXVisibleChildren":
                return [201]
            return [301]

        group_children = window_cua._collect_macos_ax_children(copy_attr, FakeCF(), 7, 1, "AXGroup")
        self.assertEqual(group_children, [101, 102])
        self.assertEqual(queried, ["AXChildren"])
        self.assertEqual(len(released), 1)

        queried.clear()
        released.clear()
        table_children = window_cua._collect_macos_ax_children(copy_attr, FakeCF(), 7, 1, "AXTable")
        self.assertEqual(table_children, [201])
        self.assertEqual(queried, ["AXVisibleChildren"])
        self.assertEqual(len(released), 1)

    def test_macos_extract_elements_falls_back_to_native_ax_when_native_cua_unavailable(self):
        rich_native = [
            {"role": "AXButton", "label": f"Campaign {i}", "value": "", "bounds": [10, 40 + i * 24, 120, 20], "enabled": True, "in_web_content": True}
            for i in range(15)
        ]
        win_list = [{"window_id": 95, "pid": 1114, "app": "Vivaldi", "bounds": [0, 0, 1400, 900]}]
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "_extract_elements_via_native_macos_cua", return_value=None),
            patch.object(window_cua, "list_windows", return_value=win_list),
            patch.object(window_cua, "_extract_macos_elements_native_ax", return_value=rich_native),
        ):
            elems = window_cua.extract_window_elements(95, max_elements=50)
            queried = window_cua.extract_window_elements(95, max_elements=50, query="Campaign 7")
        self.assertEqual(len(elems), 15)
        self.assertEqual(len(queried), 1)
        self.assertEqual(queried[0]["label"], "Campaign 7")

    def test_macos_foreground_burst_and_optional_query_skip(self):
        hid_clicks = []
        ax_calls = []
        big_win = [{"window_id": 4717, "pid": 92955, "app": "Vivaldi", "bounds": [221, 169, 2011, 1769]}]
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "_fast_window_metadata_list", return_value=big_win),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=92955),
            patch.object(window_cua, "_perform_macos_native_ax_action", side_effect=lambda *a, **kw: ax_calls.append(a) or True),
            patch.object(window_cua, "_dispatch_macos_click", side_effect=lambda *a, **kw: hid_clicks.append((a, kw)) or True),
        ):
            # foreground-burst dispatches real HID click at absolute window coords (pid=0) bypassing AXPress
            window_cua.dispatch_window_action(
                4717,
                {"type": "click", "x": 780, "y": 837, "button": "left", "double": False},
                mode="foreground-burst",
            )
            self.assertEqual(ax_calls, [])
            self.assertEqual(hid_clicks[-1][0], (221 + 780, 169 + 837))
            self.assertEqual(hid_clicks[-1][1]["pid"], 0)

        # required=False survives validate_actions and skips missing query cleanly
        validated = window_cua.validate_actions([{"type": "click", "query": "MissingOpt", "required": False}])
        self.assertIs(validated[0]["required"], False)
        with patch.object(window_cua, "_resolve_action_selector", side_effect=ValueError("not found")):
            meta = window_cua.dispatch_window_action(4717, validated[0])
        self.assertTrue(meta.get("skipped"))

    def test_macos_native_cua_backend_extract_dispatch_scroll_scaling_and_error_propagation(self):
        self.assertEqual(window_cua._macos_scroll_delta_to_lines(-15), -15)
        self.assertEqual(window_cua._macos_scroll_delta_to_lines(8), 8)
        self.assertEqual(window_cua._macos_scroll_delta_to_lines(-120), -3)
        self.assertEqual(window_cua._macos_scroll_delta_to_lines(-240), -6)
        self.assertEqual(window_cua._macos_scroll_delta_to_lines(600), 15)

        class FakeNativeClient:
            def __init__(self):
                self.inspected = set()
                self.act_calls = []
                self.fail_next = False

            def has_inspected(self, wid):
                return int(wid) in self.inspected

            def inspect_window(self, wid, max_elements=180):
                self.inspected.add(int(wid))
                return {
                    "window_id": int(wid),
                    "elements": [
                        {
                            "id": "e1",
                            "role": "AXPopUpButton",
                            "label": "Export",
                            "value": "",
                            "bounds": [420, 180, 90, 28],
                            "enabled": True,
                            "selected": False,
                            "in_web_content": True,
                            "is_tab": False,
                        },
                        {
                            "id": "e2",
                            "role": "AXMenuItem",
                            "label": "Download CSV",
                            "value": "",
                            "bounds": [420, 214, 140, 28],
                            "enabled": True,
                            "selected": False,
                            "in_web_content": True,
                            "is_tab": False,
                        },
                    ],
                }

            def act(self, wid, actions, allow_activate=False, timeout=20.0):
                self.act_calls.append((int(wid), list(actions), allow_activate))
                if self.fail_next:
                    self.fail_next = False
                    return {
                        "content": [{
                            "type": "text",
                            "text": (
                                "window_id=77 any_failed=true\n"
                                "  - click: ok=false tier=window_owned_by_other_agent\n"
                                "--- WINDOW LEASE CONFLICT ---\n"
                                "Window 77 is actively leased by another agent (owner=kdp-batch1).\n"
                                "--- AX TREE ---\n"
                                "e1 button \"Export\""
                            ),
                        }],
                        "isError": False,
                    }
                return {"content": [{"type": "text", "text": "window_id=77 any_failed=false\n  - click: ok=true tier=tier3_skylight_bg"}], "isError": False}

        fake_client = FakeNativeClient()
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "_get_native_macos_cua_client", return_value=fake_client),
            patch.object(window_cua, "_dispatch_macos_click") as legacy_click,
        ):
            elems = window_cua.extract_window_elements(77, max_elements=50)
            self.assertEqual(len(elems), 2)
            self.assertEqual(elems[0]["cua_id"], "e1")
            self.assertEqual(elems[1]["label"], "Download CSV")

            # Coordinate click goes through native cua_act (never raw CGEventPostToPid)
            window_cua.dispatch_window_action(77, {"type": "click", "x": 850, "y": 540, "button": "left", "double": False})
            self.assertEqual(fake_client.act_calls[-1][1][0], {"type": "click", "button": "left", "double": False, "x": 850, "y": 540})

            # Scroll converts Win32 wheel delta -240 into -6 line units
            window_cua.dispatch_window_action(77, {"type": "scroll", "x": 850, "y": 540, "delta": -240})
            self.assertEqual(fake_client.act_calls[-1][1][0], {"type": "scroll", "delta": -6, "x": 850, "y": 540})

            # set_value maps to native cua type(clear=True) so React/web inputs get real keystrokes
            window_cua.dispatch_window_action(77, {"type": "set_value", "x": 200, "y": 300, "value": "hello", "submit": True})
            self.assertEqual(
                fake_client.act_calls[-1][1][0],
                {"type": "type", "value": "hello", "clear": True, "submit": True, "x": 200, "y": 300},
            )

            # Query-resolved element from live native inspect reuses cached cua_id directly
            window_cua.dispatch_window_action(77, {"type": "click", "query": "Download CSV", "button": "left", "double": False})
            self.assertEqual(fake_client.act_calls[-1][1][0]["id"], "e2")

            # Native cua failure preserves failing step line & WINDOW LEASE CONFLICT banner (never truncates to line 1!)
            fake_client.fail_next = True
            with self.assertRaises(ValueError) as err_ctx:
                window_cua.dispatch_window_action(77, {"type": "click", "x": 10, "y": 10, "button": "left", "double": False})
            err_msg = str(err_ctx.exception)
            self.assertIn("tier=window_owned_by_other_agent", err_msg)
            self.assertIn("WINDOW LEASE CONFLICT", err_msg)
            self.assertIn("owner=kdp-batch1", err_msg)
            self.assertNotIn("--- AX TREE ---", err_msg)

            legacy_click.assert_not_called()

    def test_native_macos_client_helpers_cross_platform(self):
        import _macos_native_client as mnc

        with patch.dict(window_cua.os.environ, {"CUA_AGENT_ID": "env-agent"}, clear=False):
            self.assertEqual(window_cua.get_active_agent_id(), "env-agent")
            with window_cua._scoped_agent_id("explicit-agent"):
                self.assertEqual(window_cua.get_active_agent_id(), "explicit-agent")
            self.assertEqual(window_cua.get_active_agent_id(), "env-agent")
        self.assertEqual(mnc.macos_scroll_delta_to_lines(-240), -6)
        self.assertEqual(mnc.macos_scroll_delta_to_lines(12), 12)
        summary = mnc.format_native_cua_failure(
            "wid=77 any_failed=true\n  - click: ok=false tier=window_owned_by_other_agent\n"
            "--- WINDOW LEASE CONFLICT ---\nowner=worker-1\n--- AX TREE ---\ne1 button"
        )
        self.assertIn("tier=window_owned_by_other_agent", summary)
        self.assertIn("WINDOW LEASE CONFLICT", summary)
        self.assertIn("owner=worker-1", summary)
        self.assertNotIn("e1 button", summary)

    @unittest.skipIf(sys.platform == "win32", "POSIX stdio pipe client for compiled macOS cua binary")
    def test_native_macos_client_stdio_framing_cli_bridge_agent_id_and_eof_recovery(self):
        fake_bin = self.root / "fake_cua_server.py"
        state_file = self.root / "fake_cua_starts.txt"
        fake_bin.write_text(
            f"""#!{sys.executable}
import json, sys
with open({str(state_file)!r}, "a", encoding="utf-8") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\\n")
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    rid = msg.get("id")
    method = msg.get("method")
    if method == "initialize":
        resp = {{"jsonrpc": "2.0", "id": rid, "result": {{"serverInfo": {{"name": "cua"}}}}}}
    elif method == "tools/call":
        params = msg.get("params") or {{}}
        tname = params.get("name")
        targs = params.get("arguments") or {{}}
        if tname == "_cli_inspect":
            if "--cli-bridge" not in sys.argv:
                resp = {{"jsonrpc": "2.0", "id": rid, "result": {{"content": [{{"type": "text", "text": "denied"}}], "isError": True}}}}
            else:
                payload = {{"window_id": targs.get("window_id"), "agent_id": targs.get("agent_id"), "elements": [{{"id": "e1", "role": "AXButton", "label": "Go", "bounds": [1, 2, 30, 20]}}]}}
                resp = {{"jsonrpc": "2.0", "id": rid, "result": {{"content": [{{"type": "text", "text": json.dumps(payload)}}], "isError": False}}}}
        elif tname == "cua_act":
            if targs.get("actions") == [{{"type": "crash_now"}}]:
                sys.exit(0)
            resp = {{"jsonrpc": "2.0", "id": rid, "result": {{"content": [{{"type": "text", "text": f"wid={{targs.get('window_id')}} agent={{targs.get('agent_id')}} any_failed=false"}}], "isError": False}}}}
        else:
            resp = {{"jsonrpc": "2.0", "id": rid, "result": {{"content": [], "isError": True}}}}
    else:
        resp = {{"jsonrpc": "2.0", "id": rid, "result": {{}}}}
    sys.stdout.write(json.dumps(resp) + "\\n")
    sys.stdout.flush()
""",
            encoding="utf-8",
        )
        window_cua.os.chmod(fake_bin, 0o755)

        client = window_cua._NativeMacOSCuaClient(str(fake_bin))
        try:
            with patch.dict(window_cua.os.environ, {"CUA_AGENT_ID": "env-agent"}, clear=False):
                insp = client.inspect_window(55)
                self.assertIsNotNone(insp)
                self.assertEqual(insp["agent_id"], "env-agent")
                self.assertTrue(client.has_inspected(55))

                with window_cua._scoped_agent_id("explicit-agent"):
                    act_ok = client.act(55, [{"type": "wait_ms", "ms": 5}])
                self.assertIn("agent=explicit-agent", act_ok["content"][0]["text"])
                self.assertFalse(client.has_inspected(55))

                # Trigger server EOF crash and verify automatic clean respawn on next call
                crashed = client.act(55, [{"type": "crash_now"}])
                self.assertIsNone(crashed)
                recovered = client.inspect_window(55)
                self.assertIsNotNone(recovered)
                self.assertEqual(recovered["agent_id"], "env-agent")
        finally:
            client.close()

        starts = [ln.strip() for ln in state_file.read_text(encoding="utf-8").splitlines() if ln.strip()]
        self.assertEqual(starts, ["--mcp --cli-bridge", "--mcp --cli-bridge"])

    def test_kdp_fixes_role_tab_select_file_query_focus_click_kb_guard_and_drag_finally(self):
        cache_dir = self.root / "kdp_cache"
        cache_dir.mkdir()

        # 1. resolve_element_by_query(..., role="tab") passes include_chrome=True and matches Chrome AXRadioButton tabs
        raw_browser_elems = [
            {"role": "AXRadioButton", "label": "Amazon KDP", "value": "", "bounds": [20, 8, 150, 28], "enabled": True, "in_web_content": False, "is_tab_chrome": True},
            {"role": "AXRadioButton", "label": "Amazon KDP Option", "value": "", "bounds": [40, 220, 180, 24], "enabled": True, "in_web_content": True, "is_tab_chrome": False},
            {"role": "AXButton", "label": "Save", "value": "", "bounds": [40, 300, 90, 30], "enabled": True, "in_web_content": True, "is_tab_chrome": False},
        ]
        seen_include_chrome = []

        def fake_extract(wid, max_elements=120, query=None, include_chrome=False, cache_dir=None):
            seen_include_chrome.append(include_chrome)
            return window_cua._filter_and_prioritize_elements(raw_browser_elems, max_elements, query=query, include_chrome=include_chrome)

        with patch.object(window_cua, "extract_window_elements", side_effect=fake_extract):
            tab_elem = window_cua.resolve_element_by_query(42, "Amazon KDP", role="tab", wait_ms=0, cache_dir=cache_dir)
        self.assertEqual(seen_include_chrome, [True])
        self.assertEqual(tab_elem["label"], "Amazon KDP")
        self.assertTrue(tab_elem.get("is_tab_chrome"))

        # 2. CLI select-file accepts --query, --role, --exact, --nth, and --agent-id
        upload_file = self.root / "manuscript.epub"
        upload_file.write_bytes(b"PK")
        captured_batch = []
        import io as _io
        with (
            patch.object(window_cua, "attach_interactive_desktop"),
            patch.object(window_cua, "execute_batch", side_effect=lambda wid, steps, **kw: captured_batch.append((wid, steps, kw)) or {"window_id": wid, "executed_actions": 1, "total_actions": 1, "aborted_on_user_input": False, "focus_preserved": True}),
            patch("sys.stdout", _io.StringIO()),
        ):
            window_cua.main([
                "select-file",
                "--window-id", "42",
                "--query", "Upload manuscript",
                "--role", "button",
                "--exact",
                "--nth", "1",
                "--agent-id", "kdp-batch2",
                "--path", str(upload_file),
            ])
        self.assertEqual(len(captured_batch), 1)
        self.assertEqual(captured_batch[0][0], 42)
        self.assertEqual(captured_batch[0][1][0]["query"], "Upload manuscript")
        self.assertEqual(captured_batch[0][1][0]["role"], "button")
        self.assertTrue(captured_batch[0][1][0]["exact"])
        self.assertEqual(captured_batch[0][1][0]["nth"], 1)
        self.assertEqual(captured_batch[0][2]["agent_id"], "kdp-batch2")

        # 3. --stop-on-unchanged does NOT halt on a focus-prep click immediately preceding paste/text/set_value
        static_frame = Image.new("RGBA", (240, 160), (40, 40, 40, 255))
        dispatched_types = []
        with (
            patch.object(window_cua, "get_foreground_window", return_value=10),
            patch.object(window_cua, "get_cursor_pos", return_value=(10, 10)),
            patch.object(window_cua, "_capture_window_image", return_value=static_frame),
            patch.object(window_cua, "dispatch_window_action", side_effect=lambda wid, act, **kw: dispatched_types.append(act["type"])),
        ):
            res_focus = window_cua.execute_batch(
                42,
                [{"type": "click", "x": 50, "y": 50}, {"type": "paste", "value": "Chapter 1"}],
                mode="background",
                cache_dir=cache_dir,
                stop_on_unchanged=True,
            )
        self.assertEqual(dispatched_types, ["click", "paste"])
        self.assertEqual(res_focus["executed_actions"], 2)

        # 4. foreground-burst aborts cleanly when physical keyboard activity is detected before paste/text
        fg_dispatched = []
        with (
            patch.object(window_cua, "get_foreground_window", return_value=500),
            patch.object(window_cua, "get_cursor_pos", return_value=(100, 100)),
            patch.object(window_cua, "get_idle_ms", return_value=2500),
            patch.object(window_cua, "_get_physical_keyboard_idle_ms", return_value=120),
            patch.object(window_cua, "restore_foreground_window"),
            patch.object(window_cua, "set_cursor_pos"),
            patch.object(window_cua, "dispatch_window_action", side_effect=lambda wid, act, **kw: fg_dispatched.append(act["type"])),
        ):
            res_kb_abort = window_cua.execute_batch(
                777,
                [{"type": "paste", "value": "do-not-collide"}],
                mode="foreground-burst",
                min_idle_ms=1500,
            )
        self.assertTrue(res_kb_abort["aborted_on_user_input"])
        self.assertEqual(fg_dispatched, [])

        # 5. drag releases recording cursor clicked=False in finally even if dispatch raises
        cursor_events = []
        with (
            patch.object(window_cua, "current_platform", return_value="macos"),
            patch.object(window_cua, "resolve_macos_pid_for_window", return_value=555),
            patch.object(window_cua, "_notify_recording_cursor", side_effect=lambda x, y, clicked=False: cursor_events.append((x, y, clicked))),
            patch.object(window_cua, "_dispatch_macos_via_native_cua", side_effect=ValueError("boom")),
        ):
            with self.assertRaises(ValueError):
                window_cua.dispatch_window_action(42, {"type": "drag", "from_x": 10, "from_y": 20, "to_x": 80, "to_y": 90})
        self.assertEqual(cursor_events[0], (10, 20, True))
        self.assertEqual(cursor_events[-1], (80, 90, False))

        # 6. Raw AX role aliases match simplified roles and is_tab_chrome symmetrically
        self.assertTrue(window_cua._role_matches("tab", "AXTab"))
        self.assertTrue(window_cua._role_matches("button", "AXButton"))
        self.assertTrue(window_cua._role_matches("AXPopUpButton", "AXButton"))
        self.assertIsNotNone(
            window_cua._score_query_match(
                {"label": "Computer files", "role": "AXRadioButton", "is_tab_chrome": True},
                "computer files",
                role="AXTab",
            )
        )


if __name__ == "__main__":
    unittest.main()
