#!/usr/bin/env python3
"""Persistent Windows Computer-Use stdio MCP server backed by window_cua.py."""

from __future__ import annotations

import base64
import ctypes
import importlib.util
import json
import os
import sys
import threading
import time
from concurrent.futures import Future, ThreadPoolExecutor
from pathlib import Path
from typing import Any

_THIS_DIR = str(Path(__file__).resolve().parent)
if _THIS_DIR not in sys.path:
    sys.path.insert(0, _THIS_DIR)

from win_batch import execute_batch  # noqa: E402
from win_cache import ElementCache, ROLE_ALIASES, format_ax_diff, format_ax_lines, simplify_role  # noqa: E402
from win_capture import (  # noqa: E402
    capture_jpeg_and_digest,
    capture_prepared_pil,
    compose_collage_image,
    compute_coord_space,
    encode_pil_to_jpeg,
    image_visual_digest,
)
from win_coord import ConcurrencyCoordinator  # noqa: E402
from win_input import FocusStealPreventer, cascade_window_if_overlapping, open_url_background, titles_match_for_tab_guard  # noqa: E402
from win_overlay import WinVirtualCursorOverlay  # noqa: E402
from win_sendinput import is_live_win32  # noqa: E402
from win_uia import PersistentUIAWorker, UIAEnablementCache  # noqa: E402


SERVER_NAME = "cua"
SERVER_VERSION = "1.0.0"

MCP_TOOLS_SCHEMA: list[dict[str, Any]] = [
    {
        "name": "cua_windows",
        "description": "List visible desktop windows (window_id, pid, app, title, rect, focus, owner) or open an app/URL without stealing focus.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "open_app": {"type": "string", "description": "Optional app name or executable path to launch without stealing focus"},
                "open_url": {"type": "string", "description": "Optional URL to open in default browser without stealing focus"},
                "new_window": {
                    "type": "boolean",
                    "description": "Optional; when true with open_app or open_url, opens a dedicated browser window sharing the active logged-in profile without stealing focus, auto-cascades away from sibling leased windows, and reports new_window_id",
                },
                "agent_id": {
                    "type": "string",
                    "description": "Optional stable caller identifier for multi-agent window lease ownership",
                },
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "cua_observe",
        "description": "Single-turn capture: screenshot AND cached UI element list (id e1..eN, hoisted tabs, selected/disabled flags) of window_id in unified coord_space pixels without stealing focus; supports optional crop and save_path.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "window_id": {"type": "integer"},
                "image": {"type": "boolean", "description": "Default true; set false for instant text-only element refresh"},
                "ax": {"type": "boolean", "description": "Default true"},
                "max_edge": {"type": "integer", "description": "Longest edge cap in px (default 1280)"},
                "save_path": {"type": "string", "description": "Optional .png or .jpg path to write captured frame directly without shell scripts"},
                "crop": {"type": "array", "items": {"type": "integer"}, "description": "Optional [x, y, w, h] crop rectangle in coord_space pixels"},
                "agent_id": {"type": "string", "description": "Optional stable caller identifier to claim/refresh this window lease"},
            },
            "required": ["window_id"],
            "additionalProperties": False,
        },
    },
    {
        "name": "cua_act",
        "description": "Execute a batched sequence of background-first actions in unified coord_space (Tier 1 verified UIA -> Tier 3 Win32 HWND/PostMessageW with focus-steal guard -> Tier 4 HID-idle-gated assist) and return post-action elements + conditional screenshot in one turn. Call cua_observe first before acting; pass agent_id when multiple agents share one browser across dedicated windows.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "window_id": {"type": "integer"},
                "actions": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "description": 'e.g. {"type":"click","id":"e4"} (optional modifiers, foreground) or {"type":"hover","id":"e4"} or {"type":"select","id":"e5","option":"Programming"} (also accepts query/role or x,y) or {"type":"select_file","path":"C:\\\\path\\\\file.png","id":"e6"} (optional trigger id/query/x,y; drives native file dialog) or {"type":"type","id":"e2","value":"hi","submit":true} (already focuses and replaces field — pass append:true, clear:false, or shift_enter_newlines:true for chats) or {"type":"key","value":"ctrl+l","hold_ms":0} (optional foreground) or {"type":"scroll","delta":-5,"dx":0} or {"type":"drag","from_x":100,"from_y":200,"to_x":300,"to_y":200} or {"type":"stroke","points":[[100,100],[180,140],[220,220]],"closed":false} (continuous multi-point path without lifting button; also works on drag.points) or {"type":"wait_text","query":"Confirm","ms":2500} or {"type":"wait_gone","query":"Confirm","ms":2500} or {"type":"wait_change","ms":2500} or {"type":"wait_ms","ms":500} or {"type":"capture","crop":[100,100,640,360],"label":"Step 1"}',
                    },
                },
                "observe_after": {"type": "boolean", "description": "Default true"},
                "ax_mode": {
                    "type": "string",
                    "enum": ["auto", "diff", "full"],
                    "description": "Default auto (compact AX diff when title stays the same and changes are localized, full AX otherwise)",
                },
                "image": {
                    "type": "string",
                    "enum": ["auto", "always", "never"],
                    "description": "Default auto (inline JPEG only on canvas/visual apps or step failure)",
                },
                "allow_activate": {
                    "type": "boolean",
                    "description": "Default true; permit HID-idle-gated cursor/focus fallback if background tiers show no visual change",
                },
                "stop_on_error": {
                    "type": "boolean",
                    "description": "Default true; halt remaining batch steps immediately after any failed step",
                },
                "settle_ms": {"type": "integer", "description": "Optional post-batch settle delay in ms (default 90, 0 after wait steps)"},
                "max_edge": {"type": "integer", "description": "Default 1280"},
                "collage_path": {
                    "type": "string",
                    "description": "Optional .png or .jpg path to stitch all capture actions in this batch into a single <=1536px labeled grid collage natively",
                },
                "agent_id": {
                    "type": "string",
                    "description": "Optional stable caller identifier; verifies/refreshes cooperative window lease before mutating",
                },
            },
            "required": ["window_id", "actions"],
            "additionalProperties": False,
        },
    },
    {
        "name": "cua_close_stream",
        "description": "Release cached element handles, persistent UIA worker state, and window lease cleanly for one window_id, one agent_id, or unprotected windows.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "window_id": {"type": "integer"},
                "agent_id": {
                    "type": "string",
                    "description": "Optional caller identifier; when window_id is omitted, closes only windows leased by this agent_id",
                },
                "force": {
                    "type": "boolean",
                    "description": "Default false; set true to force-close all windows including active leases",
                },
            },
            "additionalProperties": False,
        },
    },
]


def resolve_window_cua_path() -> Path:
    env_override = os.environ.get("CUA_WINDOW_SCRIPT")
    if env_override:
        cand = Path(env_override).expanduser().resolve()
        if cand.is_file():
            return cand
    here = Path(__file__).resolve()
    for parent_idx in (1, 3):
        if parent_idx < len(here.parents):
            cand = here.parents[parent_idx] / "skills" / "computer-use" / "scripts" / "window_cua.py"
            if cand.is_file():
                return cand
    home_hub = Path.home() / ".agents" / "skills" / "computer-use" / "scripts" / "window_cua.py"
    if home_hub.is_file():
        return home_hub
    raise FileNotFoundError("Could not locate skills/computer-use/scripts/window_cua.py")


def load_window_cua(script_path: Path | None = None):
    target = Path(script_path) if script_path is not None else resolve_window_cua_path()
    spec = importlib.util.spec_from_file_location("cua_window_engine", str(target))
    if spec is None or spec.loader is None:
        raise ImportError(f"Unable to load module spec from {target}")
    module = importlib.util.module_from_spec(spec)
    sys.modules["cua_window_engine"] = module
    spec.loader.exec_module(module)
    return module


class CuaWindowsServer:
    """Unified 4-tool CUA MCP handler for Windows reusing window_cua.py."""

    def __init__(
        self,
        cua_mod: Any = None,
        uia_worker: PersistentUIAWorker | None = None,
        overlay: Any = None,
        coord: ConcurrencyCoordinator | None = None,
    ):
        self._cua_mod = cua_mod
        self.uia = uia_worker if uia_worker is not None else PersistentUIAWorker()
        self.cache = ElementCache()
        self.uia_enablement = UIAEnablementCache()
        self.coord = coord if coord is not None else ConcurrencyCoordinator()
        self.focus_guard = FocusStealPreventer(coordinator=self.coord)
        self._digest_lock = threading.Lock()
        self._last_visual_digest: dict[int, bytes] = {}
        if overlay is not None:
            self.overlay = overlay
        elif cua_mod is None and uia_worker is None:
            self.overlay = WinVirtualCursorOverlay()
        else:
            self.overlay = None

    @property
    def cua(self) -> Any:
        if self._cua_mod is None:
            self._cua_mod = load_window_cua()
        return self._cua_mod

    @staticmethod
    def _find_window(windows: list[dict[str, Any]], wid: int) -> dict[str, Any] | None:
        for win in windows:
            if int(win.get("window_id", 0)) == int(wid):
                return win
        return None

    def _walk_and_cache(self, win_info: dict[str, Any], preserve_ids: bool = False) -> list[dict[str, Any]]:
        wid = int(win_info["window_id"])
        pid = int(win_info.get("pid") or 0)
        bounds = win_info.get("bounds") or [0, 0, 1280, 720]
        freshly_enabled = self.uia_enablement.apply_if_needed(pid, wid, self.cua)
        raw: list[dict[str, Any]] = []
        all_tabs: list[dict[str, Any]] = []
        uia_ok = False
        has_doc = False
        if self.uia.is_supported():
            if hasattr(self.uia, "extract_full"):
                raw, all_tabs, uia_ok, has_doc = self.uia.extract_full(wid, bounds, freshly_enabled=freshly_enabled)
            elif hasattr(self.uia, "extract_detailed"):
                raw, uia_ok, has_doc = self.uia.extract_detailed(wid, bounds, freshly_enabled=freshly_enabled)
            else:
                try:
                    raw = self.uia.extract(wid, bounds, freshly_enabled=freshly_enabled)
                except TypeError:
                    raw = self.uia.extract(wid, bounds)
                uia_ok = bool(raw)
        if not raw and not uia_ok:
            raw = self.cua._extract_elements_safe(wid, max_elements=150, include_chrome=True) or []
        entries = self.cache.set_entries(wid, raw, all_tabs=all_tabs if all_tabs else None, preserve_ids=preserve_ids)
        has_tabs = any(item.get("is_tab") for item in entries)
        if has_doc or (len(entries) > 4 and not has_tabs):
            self.uia_enablement.mark_ready(pid)
        return entries

    def handle_tool_call(self, name: str, args: dict[str, Any]) -> dict[str, Any]:
        t0 = time.perf_counter()
        agent_id = self.coord.sanitize_agent_id(args.get("agent_id"))

        if name == "cua_windows":
            open_app = args.get("open_app")
            open_url = args.get("open_url")
            new_window = bool(args.get("new_window", False))
            spawned_wid: int | None = None
            has_app = isinstance(open_app, str) and bool(open_app.strip())
            has_url = isinstance(open_url, str) and bool(open_url.strip())
            if new_window and (has_app or has_url):
                hid_lock = self.coord.acquire_hid_lock(timeout_s=15.0)
                pid_lock = None
                try:
                    if hid_lock is not None:
                        pre_wins = self.cua.list_windows()
                        app_low = open_app.strip().lower() if has_app else ""
                        target_pid = 0
                        for pw in pre_wins:
                            pa = str(pw.get("app") or "").strip().lower()
                            if app_low and (pa == app_low or app_low in pa):
                                target_pid = int(pw.get("pid") or 0)
                                break
                            if not app_low and pa in {"chrome", "vivaldi", "brave", "firefox", "msedge"}:
                                target_pid = int(pw.get("pid") or 0)
                                break
                        if target_pid > 0:
                            pid_lock = self.coord.acquire_pid_lock(target_pid, timeout_s=15.0)
                        if target_pid <= 0 or pid_lock is not None:
                            spawned_wid = open_url_background(
                                self.cua,
                                url=open_url.strip() if has_url else "about:blank",
                                app_hint=open_app.strip() if has_app else None,
                            )
                            if spawned_wid:
                                post_wins = self.cua.list_windows()
                                spawned_win = self._find_window(post_wins, spawned_wid)
                                spawned_pid = int((spawned_win or {}).get("pid") or target_pid or 0)
                                self.coord.claim_or_refresh_lease(
                                    spawned_wid, spawned_pid, agent_id, require_ownership=False
                                )
                                siblings = self.coord.active_leased_windows(spawned_pid, spawned_wid)
                                if siblings:
                                    cascade_window_if_overlapping(spawned_wid, len(siblings))
                finally:
                    if pid_lock is not None:
                        pid_lock.unlock()
                    if hid_lock is not None:
                        hid_lock.unlock()
            elif has_app:
                self.cua.launch_app(open_app.strip(), preserve_focus=True)
            elif has_url:
                spawned_wid = open_url_background(self.cua, url=open_url.strip())
            windows = self.cua.list_windows()
            lease_owners = self.coord.all_lease_owners()
            lines = []
            for w in windows:
                bx, by, bw, bh = w.get("bounds") or [0, 0, 0, 0]
                f_tag = (" FOCUSED" if w.get("focused") else "") + (" MINIMIZED" if w.get("minimized") else "")
                wid_int = int(w.get("window_id") or 0)
                owner = lease_owners.get(wid_int)
                o_tag = f" owner={owner}" if owner else ""
                lines.append(
                    f'wid={w.get("window_id")} pid={w.get("pid", 0)} app="{str(w.get("app") or "")}" title="{str(w.get("title") or "")[:64]}" rect=({bx},{by} {bw}x{bh}){f_tag}{o_tag}'
                )
            ms = (time.perf_counter() - t0) * 1000.0
            spawned_tag = f" new_window_id={spawned_wid}" if spawned_wid else ""
            header = f"windows={len(windows)}{spawned_tag} latency_ms={ms:.1f} platform={sys.platform} uia_worker={self.uia.is_supported()}"
            return {"content": [{"type": "text", "text": header + ("\n" + "\n".join(lines) if lines else "")}], "isError": False}

        if name == "cua_observe":
            wid = int(args.get("window_id") or 0)
            if wid <= 0:
                return {"content": [{"type": "text", "text": "Missing positive integer window_id"}], "isError": True}
            win_info = self._find_window(self.cua.list_windows(), wid)
            if win_info is None:
                return {"content": [{"type": "text", "text": f"Window {wid} not found"}], "isError": True}
            self.coord.claim_or_refresh_lease(wid, int(win_info.get("pid") or 0), agent_id, require_ownership=False)
            want_ax = bool(args.get("ax", True))
            want_img = bool(args.get("image", True))
            max_edge = max(384, min(1920, int(args.get("max_edge") or 1280)))
            save_path = args.get("save_path")
            crop = args.get("crop")
            crop_rect = [int(v) for v in crop] if isinstance(crop, list) and len(crop) == 4 else None

            bx, by, bw, bh = win_info.get("bounds") or [0, 0, 1280, 720]
            coord_space = compute_coord_space([bx, by, bw, bh], max_edge)
            need_capture = want_img or (isinstance(save_path, str) and save_path.strip())
            clean_save = save_path.strip() if isinstance(save_path, str) and save_path.strip() else None
            cap_result: list[Any] = [None, None]
            cap_thread: threading.Thread | None = None
            if need_capture and want_ax:
                def _run_cap() -> None:
                    try:
                        cap_result[0] = capture_jpeg_and_digest(
                            self.cua, wid, max_edge, crop=crop_rect, save_path=clean_save, target_coord_size=coord_space
                        )
                    except Exception as exc:
                        cap_result[1] = exc

                cap_thread = threading.Thread(target=_run_cap, daemon=True)
                cap_thread.start()

            entries = self._walk_and_cache(win_info) if want_ax else []
            content: list[dict[str, Any]] = []
            img_info = "image=skipped"
            obs_flat_frame = False
            if need_capture:
                try:
                    if cap_thread is not None:
                        cap_thread.join()
                        if cap_result[1] is not None:
                            raise cap_result[1]
                        jpeg_bytes, iw, ih, src_kind, saved_path, visual_digest, is_flat = cap_result[0]
                    else:
                        jpeg_bytes, iw, ih, src_kind, saved_path, visual_digest, is_flat = capture_jpeg_and_digest(
                            self.cua, wid, max_edge, crop=crop_rect, save_path=clean_save, target_coord_size=coord_space
                        )
                    if crop_rect is None:
                        coord_space = (iw, ih)
                        with self._digest_lock:
                            self._last_visual_digest[wid] = visual_digest
                        if want_ax and (not entries or all(e.get("is_tab") for e in entries)):
                            obs_flat_frame = is_flat
                    img_info = f"image={iw}x{ih} jpeg_bytes={len(jpeg_bytes)} src={src_kind}" + (f" saved={saved_path}" if saved_path else "")
                    if want_img:
                        content.append({"type": "image", "data": base64.b64encode(jpeg_bytes).decode("ascii"), "mimeType": "image/jpeg"})
                except Exception as exc:
                    img_info = f"image=failed({exc})"

            self.cache.set_coord_space(wid, coord_space)
            full_obs_title = str(win_info.get("title") or "")
            title_obs = full_obs_title[:64]
            self.cache.set_last_title(wid, full_obs_title)
            ms = (time.perf_counter() - t0) * 1000.0
            crash_tag = " renderer_crashed_or_blank=true" if obs_flat_frame else ""
            header = f'wid={wid} app="{str(win_info.get("app") or "")}" title="{title_obs}" size={bw}x{bh} coord_space={coord_space[0]}x{coord_space[1]} ax_count={len(entries)} {img_info}{crash_tag} latency_ms={ms:.1f}'
            crash_hint = (
                "\n--- RENDERER WARNING ---\nPage returned 0 content controls and a nearly blank/uniform frame "
                "(likely browser renderer crash or unloaded tab). Avoid repeating the same failing sequence more than twice; reload once or switch browsers."
                if obs_flat_frame
                else ""
            )
            body = (header + crash_hint + "\n" + format_ax_lines(entries, win_size=(bw, bh), coord_space=coord_space)) if want_ax else header
            content.insert(0, {"type": "text", "text": body})
            return {"content": content, "isError": False}

        if name == "cua_act":
            wid = int(args.get("window_id") or 0)
            if wid <= 0:
                return {"content": [{"type": "text", "text": "Missing positive integer window_id"}], "isError": True}
            win_info = self._find_window(self.cua.list_windows(), wid)
            if win_info is None:
                return {"content": [{"type": "text", "text": f"Window {wid} not found"}], "isError": True}
            actions = args.get("actions")
            if not isinstance(actions, list) or not actions:
                return {"content": [{"type": "text", "text": "Missing non-empty actions array"}], "isError": True}

            allow_activate = bool(args.get("allow_activate", True))
            observe_after = bool(args.get("observe_after", True))
            stop_on_error = bool(args.get("stop_on_error", True))
            image_policy = str(args.get("image") or "auto").lower()
            ax_mode = str(args.get("ax_mode") or "auto").lower()
            last_action = actions[-1] if isinstance(actions[-1], dict) else {}
            last_kind = str(last_action.get("type") or "").strip().lower()
            max_edge = max(384, min(1920, int(args.get("max_edge") or 1280)))
            collage_path = args.get("collage_path")

            prev_entries = self.cache.get_entries(wid)
            prev_title = self.cache.get_last_title(wid)
            logs, captures, ax_fresh = execute_batch(
                self,
                win_info,
                actions,
                allow_activate=allow_activate,
                max_edge=max_edge,
                stop_on_error=stop_on_error,
                agent_id=agent_id,
            )
            verified_tiers = {
                "tier3_win32_type_verified",
                "tier1_uia_value",
                "already_selected",
                "tier1_uia_select",
                "tier1_uia_select_verified",
                "tier1_uia_toggle_verified",
                "uia_poll",
                "timer",
            }
            all_steps_verified = bool(logs) and all(
                bool(item.get("ok")) and str(item.get("tier") or "") in verified_tiers for item in logs
            )
            if args.get("settle_ms") is not None:
                settle_ms = max(0, min(5000, int(args["settle_ms"])))
            elif (
                (not observe_after)
                or ax_fresh
                or all_steps_verified
                or (last_kind in {"wait_ms", "wait_text", "wait_gone", "wait_change"})
            ):
                settle_ms = 0
            else:
                settle_ms = 90
            first_tier = str((logs[0].get("tier") if logs else "") or "")
            is_tab_guard = first_tier == "user_switched_tab"
            is_ownership_blocked = first_tier == "window_owned_by_other_agent"
            skip_post_observe = is_tab_guard or is_ownership_blocked
            if settle_ms > 0 and not skip_post_observe:
                time.sleep(settle_ms / 1000.0)

            win_after = self._find_window(self.cua.list_windows(), wid) or win_info
            bx, by, bw, bh = win_after.get("bounds") or [0, 0, 1280, 720]
            full_title_after = str(win_after.get("title") or "")
            title_after = full_title_after[:64]
            title_stable = bool(prev_title and titles_match_for_tab_guard(prev_title, full_title_after))
            coord_space = compute_coord_space([bx, by, bw, bh], max_edge)
            eager_capture = observe_after and not skip_post_observe and image_policy == "always"
            eager_cap_box: list[Any] = [None, None]
            cap_thread: threading.Thread | None = None
            if eager_capture:
                def _run_eager_cap() -> None:
                    try:
                        eager_cap_box[0] = capture_jpeg_and_digest(
                            self.cua, wid, max_edge, target_coord_size=coord_space
                        )
                    except Exception as exc:
                        eager_cap_box[1] = exc

                cap_thread = threading.Thread(target=_run_eager_cap, daemon=True)
                cap_thread.start()
            if observe_after and not skip_post_observe:
                if settle_ms == 0 and ax_fresh:
                    cached_after = self.cache.get_entries(wid)
                    entries = cached_after if cached_after else self._walk_and_cache(win_after, preserve_ids=title_stable)
                else:
                    entries = self._walk_and_cache(win_after, preserve_ids=title_stable)
            else:
                entries = []
            if cap_thread is not None:
                cap_thread.join()
            non_visual_fail_tiers = {
                "target_not_found",
                "missing_query",
                "missing_option",
                "missing_path",
                "file_not_found",
                "invalid_points",
                "unknown_key",
                "skipped_after_failure",
                "user_switched_tab",
                "yielded_user_active",
                "aborted_user_active",
                "window_owned_by_other_agent",
                "pid_lock_timeout",
                "hid_lock_timeout",
                "uia_poll",
            }
            any_failed = any(not bool(item.get("ok")) for item in logs)
            has_visual_failure = any(
                (not bool(item.get("ok"))) and str(item.get("tier") or "") not in non_visual_fail_tiers
                for item in logs
            )
            diff_body: str | None = None
            if observe_after and not skip_post_observe:
                if ax_mode == "diff" or (ax_mode == "auto" and prev_entries and title_stable and not any_failed):
                    diff_body = format_ax_diff(prev_entries, entries, win_size=(bw, bh), coord_space=coord_space)
            ax_diff_unchanged = bool(diff_body is not None and ("(no AX changes)" in diff_body or "(no DOM changes)" in diff_body))
            visual_mutating_kinds = {"click", "select", "key", "scroll", "drag", "stroke", "path", "ax_action", "hover", "select_file"}
            had_mutating_step = any(
                bool(item.get("ok")) and str(item.get("type") or "") in visual_mutating_kinds
                for item in logs
            )
            had_canvas_draw = any(
                bool(item.get("ok")) and (str(item.get("type") or "") in {"stroke", "path"} or bool(item.get("canvas_draw")))
                for item in logs
            )
            zero_content_entries = (not entries) or (
                all(e.get("is_tab") for e in entries) and any(not e.get("is_tab") for e in prev_entries)
            )

            need_image = observe_after and not skip_post_observe and (
                image_policy == "always"
                or (image_policy == "auto" and (len(entries) < 3 or zero_content_entries or has_visual_failure or had_canvas_draw))
            )

            content = []
            img_info = "image=omitted"
            visual_changed_tag = ""
            act_flat_frame = False
            if need_image:
                try:
                    if eager_capture:
                        if eager_cap_box[1] is not None:
                            raise eager_cap_box[1]
                        cap_tuple = eager_cap_box[0]
                    else:
                        cap_tuple = capture_jpeg_and_digest(
                            self.cua, wid, max_edge, target_coord_size=coord_space
                        )
                    jpeg_bytes, iw, ih, src_kind, _, visual_digest, is_flat = cap_tuple
                    coord_space = (iw, ih)
                    with self._digest_lock:
                        self._last_visual_digest[wid] = visual_digest
                    if zero_content_entries:
                        act_flat_frame = is_flat
                    img_info = f"image={iw}x{ih} src={src_kind}"
                    content.append({"type": "image", "data": base64.b64encode(jpeg_bytes).decode("ascii"), "mimeType": "image/jpeg"})
                except Exception as exc:
                    img_info = f"image=failed({exc})"
            elif observe_after and not skip_post_observe and image_policy == "auto" and ax_diff_unchanged and had_mutating_step:
                try:
                    pil_img = capture_prepared_pil(self.cua, wid, max_edge, target_coord_size=coord_space)
                    cur_digest = image_visual_digest(pil_img)
                    with self._digest_lock:
                        prev_digest = self._last_visual_digest.get(wid)
                        self._last_visual_digest[wid] = cur_digest
                    if prev_digest is not None and cur_digest != prev_digest:
                        jpeg_bytes = encode_pil_to_jpeg(pil_img, quality=72)
                        coord_space = pil_img.size
                        img_info = f"image={pil_img.width}x{pil_img.height} src=printwindow"
                        visual_changed_tag = " visual_changed=true"
                        content.append({"type": "image", "data": base64.b64encode(jpeg_bytes).decode("ascii"), "mimeType": "image/jpeg"})
                except Exception:
                    pass

            collage_info = ""
            if isinstance(collage_path, str) and collage_path.strip() and captures:
                col_img = compose_collage_image(captures, max_width=1536)
                dest = Path(collage_path.strip()).expanduser().resolve()
                dest.parent.mkdir(parents=True, exist_ok=True)
                if dest.suffix.lower() == ".png":
                    col_img.save(dest, format="PNG")
                else:
                    col_img.save(dest, format="JPEG", quality=85, optimize=True)
                collage_info = f" collage_saved={dest} collage_size={col_img.width}x{col_img.height} tiles={len(captures)}"
            elif captures:
                collage_info = f" captures={len(captures)}"

            if observe_after and not skip_post_observe:
                self.cache.set_coord_space(wid, coord_space)
                self.cache.set_last_title(wid, full_title_after)
            ms = (time.perf_counter() - t0) * 1000.0

            def _fmt_log(item: dict[str, Any]) -> str:
                base = f'  - {item.get("type", "?")}: ok={item.get("ok", False)} tier={item.get("tier", "?")}'
                det = item.get("detail")
                return f"{base} ({det})" if det else base

            logs_text = "\n".join(_fmt_log(item) for item in logs)
            act_crash_tag = " renderer_crashed_or_blank=true" if act_flat_frame else ""
            text_out = f'wid={wid} title="{title_after}" coord_space={coord_space[0]}x{coord_space[1]} executed={len(logs)} any_failed={any_failed} {img_info}{visual_changed_tag}{act_crash_tag}{collage_info} latency_ms={ms:.1f}\n{logs_text}'
            if act_flat_frame:
                text_out += (
                    "\n--- RENDERER WARNING ---\nPage returned 0 content controls and a nearly blank/uniform frame "
                    "(likely browser renderer crash or unloaded tab). Avoid repeating the same failing sequence more than twice; reload once or switch browsers."
                )
            if is_ownership_blocked:
                owner_det = str((logs[0].get("detail") if logs else "") or "owner=other")
                text_out += (
                    f"\n--- WINDOW LEASE CONFLICT ---\nWindow {wid} is actively leased by another agent ({owner_det}). "
                    "Open your own dedicated window via cua_windows(new_window: true, agent_id: ...) or pass the matching agent_id."
                )
            elif is_tab_guard:
                expected_tab = prev_title or ""
                text_out += (
                    f'\n--- TAB GUARD ---\nActive browser tab changed from "{expected_tab}" to "{title_after}". '
                    "Yielded without sending input; re-observe or open a dedicated browser window (new_window: true)."
                )
            elif observe_after:
                if diff_body is not None:
                    text_out += "\n" + diff_body
                else:
                    text_out += f"\n--- AX ({len(entries)}) ---\n" + format_ax_lines(entries, win_size=(bw, bh), coord_space=coord_space)
            content.insert(0, {"type": "text", "text": text_out})
            return {"content": content, "isError": False}

        if name == "cua_close_stream":
            wid_raw = args.get("window_id")
            wid = int(wid_raw) if wid_raw is not None else None
            force_close = bool(args.get("force", False))
            if wid is not None:
                self.cache.clear(wid)
                self.uia.clear(wid)
                with self._digest_lock:
                    self._last_visual_digest.pop(wid, None)
                if self.overlay is not None:
                    self.overlay.hide_now(window_id=wid)
                self.coord.release_lease(wid)
                return {"content": [{"type": "text", "text": f"closed window_id={wid}"}], "isError": False}

            if agent_id and not force_close:
                owned = self.coord.release_leases_for_agent(agent_id)
                for w in owned:
                    self.cache.clear(w)
                    self.uia.clear(w)
                    with self._digest_lock:
                        self._last_visual_digest.pop(w, None)
                    if self.overlay is not None:
                        self.overlay.hide_now(window_id=w)
                list_str = ",".join(str(w) for w in owned)
                return {"content": [{"type": "text", "text": f"closed agent_id={agent_id} windows=[{list_str}]"}], "isError": False}

            if not force_close:
                protected = self.coord.protected_window_ids(excluding_agent_id=None, recent_activity_s=30.0)
                if protected:
                    with self._digest_lock:
                        digest_wids = set(self._last_visual_digest.keys())
                    candidates = self.cache.cached_window_ids() | digest_wids
                    closed_list: list[int] = []
                    for w in sorted(candidates):
                        if w in protected:
                            continue
                        self.cache.clear(w)
                        self.uia.clear(w)
                        with self._digest_lock:
                            self._last_visual_digest.pop(w, None)
                        self.coord.release_lease(w)
                        closed_list.append(w)
                    closed_str = ",".join(str(w) for w in closed_list)
                    skipped_str = ",".join(str(w) for w in sorted(protected))
                    return {
                        "content": [
                            {"type": "text", "text": f"closed window_id=SCOPED closed=[{closed_str}] skipped_active=[{skipped_str}]"}
                        ],
                        "isError": False,
                    }

            self.cache.clear(None)
            self.uia.clear(None)
            with self._digest_lock:
                self._last_visual_digest.clear()
            if self.overlay is not None:
                self.overlay.hide_now()
            self.uia_enablement.reset(None)
            self.focus_guard.disarm()
            self.uia.close()
            self.coord.clear_all_leases()
            return {"content": [{"type": "text", "text": "closed window_id=ALL"}], "isError": False}

        return {"content": [{"type": "text", "text": f"Unknown tool: {name}"}], "isError": True}

    def close(self) -> None:
        self.focus_guard.disarm()
        self.cache.clear(None)
        with self._digest_lock:
            self._last_visual_digest.clear()
        self.uia_enablement.reset(None)
        self.uia.close()
        if self.overlay is not None:
            self.overlay.close()


def _write_jsonrpc(
    out_stream: Any,
    payload: dict[str, Any],
    content_length_mode: bool,
    write_lock: threading.Lock | None = None,
) -> None:
    raw = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    frame = f"Content-Length: {len(raw)}\r\n\r\n".encode("ascii") + raw if content_length_mode else raw + b"\n"
    if write_lock is not None:
        with write_lock:
            out_stream.write(frame)
            out_stream.flush()
    else:
        out_stream.write(frame)
        out_stream.flush()


def _process_rpc_message(
    server: CuaWindowsServer,
    msg_or_bytes: bytes | dict[str, Any],
    out_stream: Any,
    content_length_mode: bool,
    write_lock: threading.Lock | None = None,
) -> None:
    if isinstance(msg_or_bytes, dict):
        msg = msg_or_bytes
    else:
        try:
            msg = json.loads(msg_or_bytes.decode("utf-8"))
        except Exception:
            return
    if not isinstance(msg, dict) or "id" not in msg:
        return
    req_id = msg["id"]
    method = str(msg.get("method") or "")
    params = msg.get("params") if isinstance(msg.get("params"), dict) else {}

    if method == "initialize":
        req_ver = str(params.get("protocolVersion") or "2024-11-05")
        supported = req_ver if req_ver in {"2025-03-26", "2024-11-05"} else "2024-11-05"
        _write_jsonrpc(
            out_stream,
            {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": supported,
                    "capabilities": {"tools": {"listChanged": False}},
                    "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
                },
            },
            content_length_mode,
            write_lock=write_lock,
        )
    elif method == "ping":
        _write_jsonrpc(out_stream, {"jsonrpc": "2.0", "id": req_id, "result": {}}, content_length_mode, write_lock=write_lock)
    elif method == "tools/list":
        _write_jsonrpc(
            out_stream, {"jsonrpc": "2.0", "id": req_id, "result": {"tools": MCP_TOOLS_SCHEMA}}, content_length_mode, write_lock=write_lock
        )
    elif method == "tools/call":
        try:
            tool_name = str(params.get("name") or "")
            tool_args = params.get("arguments") if isinstance(params.get("arguments"), dict) else {}
            result = server.handle_tool_call(tool_name, tool_args)
        except Exception as exc:
            result = {"content": [{"type": "text", "text": f"Tool error: {exc}"}], "isError": True}
        _write_jsonrpc(out_stream, {"jsonrpc": "2.0", "id": req_id, "result": result}, content_length_mode, write_lock=write_lock)
    else:
        _write_jsonrpc(
            out_stream,
            {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Method not found: {method}"}},
            content_length_mode,
            write_lock=write_lock,
        )


def _parse_rpc_frame(msg_bytes: bytes) -> dict[str, Any] | None:
    try:
        obj = json.loads(msg_bytes.decode("utf-8"))
        return obj if isinstance(obj, dict) else None
    except Exception:
        return None


def serve_stdio(server: CuaWindowsServer, in_stream: Any = None, out_stream: Any = None) -> None:
    reader = in_stream if in_stream is not None else sys.stdin.buffer
    writer = out_stream if out_stream is not None else sys.stdout.buffer
    write_lock = threading.Lock()
    futures: list[Future[None]] = []
    pool = ThreadPoolExecutor(max_workers=4, thread_name_prefix="cua-mcp-rpc")
    try:
        while True:
            first_line = reader.readline()
            if not first_line:
                break
            stripped = first_line.strip()
            if not stripped:
                continue
            if not stripped.startswith((b"{", b"[")):
                length = 0
                header_line = stripped
                while True:
                    if header_line.lower().startswith(b"content-length:"):
                        try:
                            length = int(header_line.split(b":", 1)[1].strip())
                        except ValueError:
                            length = 0
                    next_hdr = reader.readline()
                    if not next_hdr or next_hdr in {b"\r\n", b"\n"}:
                        break
                    header_line = next_hdr.strip()
                if length <= 0:
                    continue
                body = reader.read(length)
                if len(body) < length:
                    break
                parsed = _parse_rpc_frame(body)
                if parsed is None:
                    continue
                if parsed.get("method") == "tools/call":
                    futures = [f for f in futures if not f.done()]
                    futures.append(pool.submit(_process_rpc_message, server, parsed, writer, True, write_lock))
                else:
                    _process_rpc_message(server, parsed, writer, content_length_mode=True, write_lock=write_lock)
            else:
                parsed = _parse_rpc_frame(stripped)
                if parsed is None:
                    continue
                if parsed.get("method") == "tools/call":
                    futures = [f for f in futures if not f.done()]
                    futures.append(pool.submit(_process_rpc_message, server, parsed, writer, False, write_lock))
                else:
                    _process_rpc_message(server, parsed, writer, content_length_mode=False, write_lock=write_lock)
    finally:
        for fut in futures:
            try:
                fut.result()
            except Exception:
                pass
        pool.shutdown(wait=True)
        server.close()


def self_check() -> dict[str, Any]:
    engine_path = None
    engine_ok = False
    dpi_v2 = False
    desktop_ok = False
    win_count = 0
    cua_mod = None
    try:
        engine_path = str(resolve_window_cua_path())
        cua_mod = load_window_cua(Path(engine_path))
        engine_ok = True
        if is_live_win32():
            dpi_v2 = bool(cua_mod.enable_windows_dpi_awareness())
            cua_mod.attach_interactive_desktop()
            desktop_ok = bool(cua_mod.current_desktop_name())
            win_count = len(cua_mod.list_windows())
    except Exception:
        engine_ok = False
    uia_supported = PersistentUIAWorker.is_supported()
    uia_alive = False
    if uia_supported:
        probe = PersistentUIAWorker(timeout_s=5.0)
        try:
            uia_alive = probe.ping()
        finally:
            probe.close()
    oleacc_ok = bool(is_live_win32() and hasattr(getattr(ctypes.windll, "oleacc", None), "AccessibleObjectFromWindow"))
    printwin_ok = bool(is_live_win32() and hasattr(ctypes.windll.user32, "PrintWindow"))
    sendinput_ok = bool(is_live_win32() and hasattr(ctypes.windll.user32, "SendInput"))
    overlay_ok = WinVirtualCursorOverlay().enabled
    return {
        "server": SERVER_NAME,
        "version": SERVER_VERSION,
        "platform": sys.platform,
        "pillow": True,
        "window_cua_loaded": engine_ok,
        "window_cua_path": engine_path,
        "uia_worker_supported": uia_supported,
        "uia_worker_alive": uia_alive,
        "dpi_aware_v2": dpi_v2,
        "interactive_desktop": desktop_ok,
        "oleacc_available": oleacc_ok,
        "printwindow_available": printwin_ok,
        "sendinput_available": sendinput_ok,
        "overlay_available": overlay_ok,
        "windows_count": win_count,
    }


def main(argv: list[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if "--version" in args:
        print(f"{SERVER_NAME} {SERVER_VERSION} (windows-python)")
        return 0
    if "--self-check" in args:
        print(json.dumps(self_check(), indent=2))
        return 0
    if "--cli" in args:
        idx = args.index("--cli")
        if idx + 1 >= len(args):
            print('Usage: --cli \'{"tool":"cua_windows","args":{}}\'', file=sys.stderr)
            return 2
        payload = json.loads(args[idx + 1])
        srv = CuaWindowsServer()
        try:
            print(json.dumps(srv.handle_tool_call(str(payload["tool"]), payload.get("args") or {}), indent=2))
            return 0
        finally:
            srv.close()
    serve_stdio(CuaWindowsServer())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
