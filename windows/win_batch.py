#!/usr/bin/env python3
"""Batched action execution engine for the Windows CUA MCP server."""

from __future__ import annotations

import time
from pathlib import Path
from typing import Any

from PIL import Image

from win_capture import (
    capture_prepared_pil,
    mean_image_luma,
    quick_visual_digest,
    save_image_atomic,
    validate_safe_image_output_path,
)
from win_input import (
    FocusStealPreventer,
    _split_ellipsis_title,
    describe_text_mismatch,
    lines_to_wheel_delta,
    normalize_window_title_for_tab_match,
    normalize_window_title_full,
    parse_modifiers,
    text_value_matches,
    titles_match_for_tab_guard,
    wait_for_keyboard_idle,
    win32_background_click,
    win32_background_drag,
    win32_background_hover,
    win32_background_path,
    win32_background_scroll,
    win32_background_type,
    win32_background_type_detailed,
)
_ORIG_WIN32_BG_TYPE = win32_background_type
from win_sendinput import (
    is_live_win32,
    is_user_hid_active,
    run_tier4_foreground_assist,
    sendinput_click,
    sendinput_drag,
    sendinput_key_chord,
    sendinput_path,
    sendinput_scroll,
    sendinput_unicode_text,
    wait_for_user_input_pause,
)


_KNOWN_BROWSER_APPS = {
    "chrome",
    "google chrome",
    "msedge",
    "microsoft edge",
    "vivaldi",
    "brave",
    "brave browser",
    "firefox",
    "zen",
    "zen browser",
    "opera",
    "arc",
    "chromium",
}


def _detect_user_switched_tab(
    win_info: dict[str, Any],
    prev_entries: list[dict[str, Any]],
    all_tabs: list[dict[str, Any]],
    prev_title: str | None,
    actions: list[dict[str, Any]],
) -> str | None:
    app_low = str(win_info.get("app") or "").strip().lower()
    if app_low not in _KNOWN_BROWSER_APPS:
        return None
    if not prev_title or not prev_title.strip() or not prev_entries:
        return None
    non_mutating = {"wait_ms", "wait_text", "wait_gone", "wait_change", "capture", "annotate"}
    first_step: dict[str, Any] | None = None
    first_kind = ""
    for raw in actions:
        if not isinstance(raw, dict):
            continue
        step = {"type": "click", "id": raw["click"]} if isinstance(raw.get("click"), str) else raw
        k = str(step.get("type") or "").strip().lower()
        if k in non_mutating:
            continue
        first_step = step
        first_kind = k
        break
    if first_step is None:
        return None

    tabs_pool = all_tabs if all_tabs else [e for e in prev_entries if e.get("is_tab")]
    browser_strip_tabs = [t for t in tabs_pool if not t.get("in_web_content")] or tabs_pool

    # Allow explicit browser tab-strip clicks or browser tab-bar shortcuts (never bypass for in-page ARIA role="tab")
    if first_kind in {"click", "ax_action"}:
        cid = first_step.get("id") or first_step.get("element")
        if cid:
            for item in prev_entries:
                if item.get("id") == str(cid) and item.get("is_tab") and not item.get("in_web_content"):
                    return None
        if str(first_step.get("role") or "").strip().lower() == "tab":
            q = str(first_step.get("query") or "").strip().lower()
            if q:
                for bt in browser_strip_tabs:
                    bt_lbl = str(bt.get("label") or "").strip().lower()
                    if bt_lbl and (bt_lbl == q or q in bt_lbl or bt_lbl in q):
                        return None
    if first_kind == "key":
        lk = str(first_step.get("value") or first_step.get("key") or "").lower()
        if any(s in lk for s in ("ctrl+t", "ctrl+w", "ctrl+l", "ctrl+n", "ctrl+tab")):
            return None

    live_title = str(win_info.get("title") or "").strip()
    if not live_title:
        return None
    if titles_match_for_tab_guard(prev_title, live_title):
        return None

    prev_full = normalize_window_title_full(prev_title)
    live_full = normalize_window_title_full(live_title)
    sp = _split_ellipsis_title(live_full)
    live_lead = sp[0] if sp is not None else live_full

    for tab in browser_strip_tabs:
        if tab.get("selected"):
            continue
        tab_raw = str(tab.get("label") or "")
        tn = normalize_window_title_full(tab_raw)
        if len(tn) < 3:
            continue
        # Skip generic/shared substrings that were already part of the previous tab title
        if tn in prev_full and not titles_match_for_tab_guard(live_title, tab_raw):
            continue
        if (
            titles_match_for_tab_guard(live_title, tab_raw)
            or live_full.startswith(tn)
            or live_full.endswith(f" - {tn}")
            or live_full.endswith(f" | {tn}")
            or live_full.endswith(f" — {tn}")
            or (len(tn) >= 6 and tn in live_full)
            or (len(live_lead) >= 6 and tn.startswith(live_lead))
        ):
            return first_kind
    return None


def _validate_windows_key_spec(cua_mod: Any, key_spec: str) -> tuple[bool, str]:
    clean = (key_spec or "").strip()
    if not clean:
        return (False, "empty_key")
    parse_chord = getattr(cua_mod, "_parse_key_chord", None)
    resolve_vk = getattr(cua_mod, "_resolve_windows_vk", None)
    if not callable(parse_chord) or not callable(resolve_vk):
        return (True, "")
    try:
        _, tok = parse_chord(clean)
        if is_live_win32():
            import ctypes

            resolve_vk(ctypes.windll.user32, tok)
        else:
            resolve_vk(object(), tok)
        return (True, "")
    except Exception:
        return (False, f"key={clean}")


def _same_pid_other_window_yield(cua_mod: Any, wid: int, pid: int, focus_guard: FocusStealPreventer) -> bool:
    if pid <= 0 or not is_live_win32():
        return False
    get_fg = getattr(cua_mod, "get_foreground_window", None)
    if not callable(get_fg):
        return False
    try:
        cur_fg = int(get_fg() or 0)
    except Exception:
        return False
    if not cur_fg or cur_fg == int(wid):
        return False
    if focus_guard._hwnd_matches_target(cur_fg, int(wid), int(pid)):
        return not wait_for_user_input_pause(cua_mod, min_idle_ms=260, max_wait_s=0.90)
    return False


def _fresh_title(server: Any, wid: int, fallback: str) -> str:
    if is_live_win32():
        try:
            import ctypes
            import ctypes.wintypes

            user32 = ctypes.windll.user32
            hwnd = ctypes.wintypes.HWND(int(wid))
            n = int(user32.GetWindowTextLengthW(hwnd))
            if n > 0:
                buf = ctypes.create_unicode_buffer(n + 1)
                if user32.GetWindowTextW(hwnd, buf, n + 1) > 0 and buf.value:
                    return str(buf.value)
        except Exception:
            pass
    try:
        win = server._find_window(server.cua.list_windows(), wid)
        if win and win.get("title"):
            return str(win["title"])
    except Exception:
        pass
    return fallback


def _is_toggle_or_tab(matched: dict[str, Any] | None) -> bool:
    if not matched:
        return False
    return bool(matched.get("is_tab")) or matched.get("norm_role") in {"tab", "checkbox", "radio"}


def _uia_eid(matched: dict[str, Any]) -> str:
    return str(matched.get("uia_id") or matched["id"])


def _uia_act_compat(
    uia: Any,
    wid: int,
    matched: dict[str, Any],
    kind: str,
    value: str | None = None,
    action: str = "",
    root_origin: tuple[int, int] = (0, 0),
) -> dict[str, Any]:
    if hasattr(uia, "act_detailed"):
        return uia.act_detailed(
            wid,
            eid=_uia_eid(matched),
            runtime_id=matched.get("runtime_id"),
            kind=kind,
            value=value,
            action=action,
            root_origin=root_origin,
            is_tab=bool(matched.get("is_tab")),
        )
    ok, tier = uia.act(
        wid,
        eid=_uia_eid(matched),
        runtime_id=matched.get("runtime_id"),
        kind=kind,
        value=value,
        action=action,
    )
    return {"ok": ok, "tier": tier}


def _update_center_from_bounds(bounds: Any, rx: int | None, ry: int | None) -> tuple[int | None, int | None]:
    if isinstance(bounds, (list, tuple)) and len(bounds) == 4 and bounds[2] > 0 and bounds[3] > 0:
        return (int(bounds[0]) + int(bounds[2]) // 2, int(bounds[1]) + int(bounds[3]) // 2)
    return (rx, ry)


def _verify_toggle_or_tab(
    server: Any, wid: int, matched: dict[str, Any], root_origin: tuple[int, int], before_sel: bool, before_title: str, timeout_s: float = 0.14
) -> bool:
    deadline = time.monotonic() + timeout_s
    while True:
        if hasattr(server.uia, "act_detailed") and server.uia.is_supported():
            st = server.uia.act_detailed(
                wid, eid=_uia_eid(matched), runtime_id=matched.get("runtime_id"), kind="read_state", root_origin=root_origin
            )
            if st.get("ok") and bool(st.get("selected")) != before_sel:
                return True
            if not st.get("ok") and str(st.get("tier") or "") in {"uia_not_found", "uia_stale"}:
                # SPA DOM element detached/re-rendered in response to the click
                return True
        now_title = _fresh_title(server, wid, before_title)
        if before_title and now_title and not titles_match_for_tab_guard(before_title, now_title):
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.03)


def _resolve_drag_endpoint(
    server: Any, wid: int, step: dict[str, Any], prefix: str, inv_sx: float, inv_sy: float
) -> tuple[tuple[int, int] | None, bool, bool]:
    eid = step.get(f"{prefix}id") or step.get(f"{prefix}element")
    query = step.get(f"{prefix}query")
    role = step.get(f"{prefix}role")
    nth = int(step.get(f"{prefix}nth") or 0)
    has_sel = (eid is not None and str(eid).strip() != "") or (query is not None and str(query).strip() != "")
    if has_sel:
        m = server.cache.lookup(
            wid,
            eid=str(eid) if eid is not None else None,
            query=str(query) if query is not None else None,
            role=str(role) if role is not None else None,
            nth=nth,
        )
        if m is None:
            return (None, True, True)
        return ((int(m["center"][0]), int(m["center"][1])), False, True)
    if step.get(f"{prefix}x") is not None and step.get(f"{prefix}y") is not None:
        return (
            (int(round(float(step[f"{prefix}x"]) * inv_sx)), int(round(float(step[f"{prefix}y"]) * inv_sy))),
            False,
            False,
        )
    return ((0, 0), False, False)


def execute_batch(
    server: Any,
    win_info: dict[str, Any],
    actions: list[dict[str, Any]],
    allow_activate: bool,
    max_edge: int = 1280,
    stop_on_error: bool = True,
    agent_id: str | None = None,
) -> tuple[list[dict[str, Any]], list[tuple[Image.Image, str]], bool]:
    wid = int(win_info["window_id"])
    pid = int(win_info.get("pid") or 0)
    non_mutating_kinds = {"wait_ms", "wait_text", "wait_gone", "wait_change", "capture", "annotate"}
    first_mutating_kind: str | None = None
    for raw in actions:
        if not isinstance(raw, dict):
            continue
        k = "click" if isinstance(raw.get("click"), str) else str(raw.get("type") or "").strip().lower()
        if k and k not in non_mutating_kinds:
            first_mutating_kind = k
            break

    coord = getattr(server, "coord", None)
    if coord is not None:
        ok_lease, conflict_owner = coord.claim_or_refresh_lease(
            wid, pid, agent_id, require_ownership=(first_mutating_kind is not None)
        )
        if not ok_lease:
            lease_logs: list[dict[str, Any]] = [
                {
                    "type": first_mutating_kind or "act",
                    "ok": False,
                    "tier": "window_owned_by_other_agent",
                    "detail": f"owner={conflict_owner or 'other'}",
                }
            ]
            if stop_on_error and len(actions) > 1:
                for rem in actions[1:]:
                    if isinstance(rem, dict) and isinstance(rem.get("click"), str):
                        rk = "click"
                    elif isinstance(rem, dict):
                        rk = str(rem.get("type") or "?").strip().lower() or "?"
                    else:
                        rk = "?"
                    lease_logs.append({"type": rk, "ok": False, "tier": "skipped_after_failure"})
            return (lease_logs, [], False)

    pid_lock_ref: list[Any] = [None]
    fg_release_ref: list[Any] = [None]
    try:
        return _execute_batch_impl(
            server,
            win_info,
            actions,
            allow_activate=allow_activate,
            max_edge=max_edge,
            stop_on_error=stop_on_error,
            pid_lock_ref=pid_lock_ref,
            fg_release_ref=fg_release_ref,
        )
    finally:
        if fg_release_ref[0] is not None:
            fg_release_ref[0](True)
            fg_release_ref[0] = None
        if pid_lock_ref[0] is not None:
            pid_lock_ref[0].unlock()
            pid_lock_ref[0] = None


_FG_BATCH_KINDS = {"key", "hover", "move", "click", "ax_action", "type", "set_value", "scroll", "drag", "stroke", "path"}


def should_hold_foreground_after_step(actions: list[dict[str, Any]], current_index: int, allow_activate: bool) -> bool:
    if not allow_activate or current_index + 1 >= len(actions):
        return False
    for idx in range(current_index + 1, len(actions)):
        raw = actions[idx]
        if not isinstance(raw, dict):
            return False
        k = "click" if isinstance(raw.get("click"), str) else str(raw.get("type") or "").strip().lower()
        fg = bool(raw.get("foreground", False))
        if k == "wait_ms":
            ms = int(raw.get("ms") if raw.get("ms") is not None else 200)
            if ms > 1500:
                return False
            continue
        if (fg and k in _FG_BATCH_KINDS) or k == "key":
            return True
        return False
    return False


def resolve_target_wait_budget_ms(
    explicit_wait_for_ms: int | None, had_mutating_step: bool, is_optional: bool
) -> int:
    if explicit_wait_for_ms is not None:
        return max(0, min(10_000, int(explicit_wait_for_ms)))
    if is_optional:
        return 0
    return 1500 if had_mutating_step else 0


def format_overlay_action_status(verb: str, target: str | None, step_index: int, total_steps: int) -> str:
    clean = str(target or "").strip()
    if not clean:
        clipped = ""
    elif len(clean) > 22:
        clipped = " " + clean[:21] + "…"
    else:
        clipped = " " + clean
    suffix = f" ({step_index + 1}/{total_steps})" if total_steps > 1 else ""
    return f"{verb}{clipped}{suffix}"


class _WinBatchSession:
    """Cohesive per-batch execution state and focused per-action handlers for Windows CUA."""

    _NON_MUTATING_KINDS = {"wait_ms", "wait_text", "wait_gone", "wait_change", "capture", "annotate"}

    def __init__(
        self,
        server: Any,
        win_info: dict[str, Any],
        actions: list[dict[str, Any]],
        allow_activate: bool,
        max_edge: int,
        stop_on_error: bool,
        pid_lock_ref: list[Any],
        fg_release_ref: list[Any] | None = None,
    ) -> None:
        self.server = server
        self.win_info = win_info
        self.actions = actions
        self.allow_activate = allow_activate
        self.max_edge = max_edge
        self.stop_on_error = stop_on_error
        self.pid_lock_ref = pid_lock_ref
        self.wid = int(win_info["window_id"])
        self.pid = int(win_info.get("pid") or 0)
        self.bounds = win_info.get("bounds") or [0, 0, 1280, 720]
        self.root_x, self.root_y, self.win_w, self.win_h = [int(v) for v in self.bounds]
        self.root_origin = (self.root_x, self.root_y)
        self.coord = getattr(server, "coord", None)
        self.focus_guard: FocusStealPreventer = server.focus_guard
        self.overlay = getattr(server, "overlay", None)

        self.cs_size = server.cache.get_coord_space(self.wid) or (self.win_w, self.win_h)
        cs_w, cs_h = self.cs_size
        self.inv_sx = (float(self.win_w) / float(cs_w)) if cs_w > 0 else 1.0
        self.inv_sy = (float(self.win_h) / float(cs_h)) if cs_h > 0 else 1.0

        self.logs: list[dict[str, Any]] = []
        self.captures: list[tuple[Image.Image, str]] = []
        self.cache_dirty = False
        self.ax_fresh = False
        self.had_mutating_step = False
        self.batch_fg: dict[str, Any] = {
            "active": False,
            "hid_lock": None,
            "pid_lock": None,
            "prev_fg": 0,
            "orig_cursor": None,
            "last_cursor": None,
        }
        if fg_release_ref is not None:
            fg_release_ref[0] = self.release_batch_fg

    def ensure_pid_lock(self) -> bool:
        if self.coord is None or self.pid_lock_ref[0] is not None:
            return True
        handle = self.coord.acquire_pid_lock(self.pid, timeout_s=15.0)
        if handle is None:
            return False
        self.pid_lock_ref[0] = handle
        return True

    def release_pid_lock(self) -> None:
        if self.pid_lock_ref[0] is not None:
            self.pid_lock_ref[0].unlock()
            self.pid_lock_ref[0] = None

    def release_batch_fg(self, restore_focus_and_cursor: bool = True) -> None:
        if not self.batch_fg["active"]:
            return
        self.batch_fg["active"] = False
        prev_fg_saved = int(self.batch_fg["prev_fg"] or 0)
        orig_cursor = self.batch_fg["orig_cursor"]
        last_cursor = self.batch_fg["last_cursor"]
        self.batch_fg["prev_fg"] = 0
        self.batch_fg["orig_cursor"] = None
        self.batch_fg["last_cursor"] = None
        try:
            if restore_focus_and_cursor:
                get_pos = getattr(self.server.cua, "get_cursor_pos", None)
                set_pos = getattr(self.server.cua, "set_cursor_pos", None)
                restore_fg = getattr(self.server.cua, "restore_foreground_window", None)
                user_moved = False
                ref_pos = last_cursor or orig_cursor
                if ref_pos is not None and callable(get_pos):
                    try:
                        cur_pos = get_pos()
                        if cur_pos is not None and (abs(cur_pos[0] - ref_pos[0]) > 16 or abs(cur_pos[1] - ref_pos[1]) > 16):
                            user_moved = True
                    except Exception:
                        pass
                if not user_moved:
                    if orig_cursor is not None and callable(set_pos):
                        try:
                            set_pos(orig_cursor)
                        except Exception:
                            pass
                    if prev_fg_saved and prev_fg_saved != self.wid and callable(restore_fg):
                        try:
                            restore_fg(prev_fg_saved)
                        except Exception:
                            pass
        finally:
            if self.batch_fg["pid_lock"] is not None:
                self.batch_fg["pid_lock"].unlock()
                self.batch_fg["pid_lock"] = None
            if self.batch_fg["hid_lock"] is not None:
                self.batch_fg["hid_lock"].unlock()
                self.batch_fg["hid_lock"] = None

    def run_in_batch_fg(self, hold_after: bool, body: Any) -> tuple[bool, bool, bool]:
        get_fg = getattr(self.server.cua, "get_foreground_window", None)
        restore_fg = getattr(self.server.cua, "restore_foreground_window", None)
        get_pos = getattr(self.server.cua, "get_cursor_pos", None)
        if not self.batch_fg["active"]:
            self.release_pid_lock()
            hl = self.coord.acquire_hid_lock(timeout_s=15.0) if self.coord is not None else None
            if self.coord is not None and hl is None:
                return (False, False, True)
            pl = self.coord.acquire_pid_lock(self.pid, timeout_s=15.0) if self.coord is not None else None
            if self.coord is not None and pl is None:
                if hl is not None:
                    hl.unlock()
                return (False, False, True)
            if is_user_hid_active(self.server.cua):
                if pl is not None:
                    pl.unlock()
                if hl is not None:
                    hl.unlock()
                return (False, True, False)
            prev_fg_now = int(get_fg() or 0) if callable(get_fg) else 0
            orig_cur = get_pos() if callable(get_pos) else None
            self.batch_fg.update(
                {
                    "active": True,
                    "hid_lock": hl,
                    "pid_lock": pl,
                    "prev_fg": prev_fg_now,
                    "orig_cursor": orig_cur,
                    "last_cursor": None,
                }
            )
            try:
                self.focus_guard.disarm(pid=self.pid)
            except TypeError:
                self.focus_guard.disarm()
            if callable(restore_fg) and prev_fg_now != self.wid:
                try:
                    restore_fg(self.wid)
                    time.sleep(0.055)
                except Exception:
                    pass
        else:
            ref_pos = self.batch_fg["last_cursor"] or self.batch_fg["orig_cursor"]
            user_moved = False
            if ref_pos is not None and callable(get_pos):
                try:
                    cur_pos = get_pos()
                    if cur_pos is not None and (abs(cur_pos[0] - ref_pos[0]) > 16 or abs(cur_pos[1] - ref_pos[1]) > 16):
                        user_moved = True
                except Exception:
                    pass
            fg_stolen = False
            if callable(get_fg):
                try:
                    cur_fg = int(get_fg() or 0)
                    if cur_fg and not self.focus_guard._hwnd_matches_target(cur_fg, self.wid, self.pid):
                        fg_stolen = True
                except Exception:
                    pass
            if user_moved or fg_stolen:
                self.release_batch_fg(restore_focus_and_cursor=False)
                return (False, True, False)

        ok_res = bool(body())
        self.batch_fg["last_cursor"] = get_pos() if callable(get_pos) else self.batch_fg["last_cursor"]
        time.sleep(0.03)
        if not hold_after:
            self.release_batch_fg(restore_focus_and_cursor=True)
        return (ok_res, False, False)

    def notify_overlay(
        self, rx_val: int | None, ry_val: int | None, click: bool, status_text: str | None = None
    ) -> None:
        if self.overlay is not None and rx_val is not None and ry_val is not None:
            try:
                self.overlay.move_and_pulse(
                    self.root_x + int(rx_val),
                    self.root_y + int(ry_val),
                    click=click,
                    window_id=self.wid,
                    bounds=self.bounds,
                    status_text=status_text,
                )
            except TypeError:
                try:
                    self.overlay.move_and_pulse(
                        self.root_x + int(rx_val),
                        self.root_y + int(ry_val),
                        click=click,
                        window_id=self.wid,
                        bounds=self.bounds,
                    )
                except TypeError:
                    self.overlay.move_and_pulse(self.root_x + int(rx_val), self.root_y + int(ry_val), click=click)

    def refresh_live_bounds(
        self, m: dict[str, Any] | None, cur_rx: int | None, cur_ry: int | None
    ) -> tuple[int | None, int | None]:
        if m is None or not is_live_win32() or not hasattr(self.server.uia, "act_detailed") or not self.server.uia.is_supported():
            return (cur_rx, cur_ry)
        st = self.server.uia.act_detailed(
            self.wid, eid=_uia_eid(m), runtime_id=m.get("runtime_id"), kind="read_state", root_origin=self.root_origin
        )
        if st.get("ok"):
            return _update_center_from_bounds(st.get("bounds"), cur_rx, cur_ry)
        return (cur_rx, cur_ry)

    def record(self, entry: dict[str, Any], step_idx: int) -> bool:
        self.logs.append(entry)
        step_ok = bool(entry.get("ok"))
        step_type = str(entry.get("type") or "").strip().lower()
        step_tier = str(entry.get("tier") or "")
        if (
            step_ok
            and step_type not in self._NON_MUTATING_KINDS
            and step_tier not in {"optional_not_found", "optional_timeout", "already_selected", "already_in_view"}
        ):
            self.had_mutating_step = True
        if not step_ok and self.stop_on_error:
            for rem in self.actions[step_idx + 1 :]:
                if isinstance(rem, dict) and isinstance(rem.get("click"), str):
                    rem_kind = "click"
                elif isinstance(rem, dict):
                    rem_kind = str(rem.get("type") or "?").strip().lower() or "?"
                else:
                    rem_kind = "?"
                self.logs.append({"type": rem_kind, "ok": False, "tier": "skipped_after_failure"})
            return False
        return True

    def run(self) -> tuple[list[dict[str, Any]], list[tuple[Image.Image, str]], bool]:
        prev_entries = self.server.cache.get_entries(self.wid)
        prev_tabs = self.server.cache.get_all_tabs(self.wid) if hasattr(self.server.cache, "get_all_tabs") else []
        prev_title = self.server.cache.get_last_title(self.wid)
        blocked_kind = _detect_user_switched_tab(self.win_info, prev_entries, prev_tabs, prev_title, self.actions)
        if blocked_kind is not None:
            guard_logs: list[dict[str, Any]] = [{"type": blocked_kind, "ok": False, "tier": "user_switched_tab"}]
            if self.stop_on_error and len(self.actions) > 1:
                for rem in self.actions[1:]:
                    if isinstance(rem, dict) and isinstance(rem.get("click"), str):
                        rk = "click"
                    elif isinstance(rem, dict):
                        rk = str(rem.get("type") or "?").strip().lower() or "?"
                    else:
                        rk = "?"
                    guard_logs.append({"type": rk, "ok": False, "tier": "skipped_after_failure"})
            return (guard_logs, [], False)

        if not prev_entries:
            self.server._walk_and_cache(self.win_info)

        for step_idx, raw_step in enumerate(self.actions):
            if not isinstance(raw_step, dict):
                if not self.record({"type": "?", "ok": False, "tier": "invalid_step"}, step_idx):
                    break
                continue
            step = {"type": "click", "id": raw_step["click"]} if isinstance(raw_step.get("click"), str) else dict(raw_step)
            kind = str(step.get("type") or "").strip().lower()
            next_raw = (
                self.actions[step_idx + 1]
                if (step_idx + 1 < len(self.actions) and isinstance(self.actions[step_idx + 1], dict))
                else {}
            )
            next_kind = "click" if isinstance(next_raw.get("click"), str) else str(next_raw.get("type") or "").strip().lower()
            eid = step.get("id") or step.get("element")
            query = step.get("query")
            role = step.get("role")
            nth = int(step.get("nth") or 0)
            is_optional = bool(step.get("optional", False))
            explicit_wait_for_ms = int(step["wait_for_ms"]) if step.get("wait_for_ms") is not None else None

            if kind == "wait_ms":
                if not self._handle_wait_ms(step, step_idx):
                    break
                continue
            if kind in {"wait_text", "wait_gone"}:
                if not self._handle_wait_text_or_gone(step, step_idx, kind, query, role, is_optional=is_optional):
                    break
                continue
            if kind == "wait_change":
                if not self._handle_wait_change(step, step_idx, is_optional=is_optional):
                    break
                continue

            step_explicit_fg = bool(step.get("foreground", False)) and self.allow_activate
            step_continues_fg = (
                self.batch_fg["active"]
                and self.allow_activate
                and ((step_explicit_fg and kind in _FG_BATCH_KINDS) or kind == "key")
            )
            if not step_continues_fg and kind != "wait_ms":
                self.release_batch_fg()
            needs_pid_lock = (
                kind not in self._NON_MUTATING_KINDS
                and kind != "select_file"
                and not step_explicit_fg
                and not step_continues_fg
            )
            if needs_pid_lock:
                if kind == "key":
                    key_spec_pre = str(step.get("value") or step.get("key") or "")
                    key_ok_pre, key_err_pre = _validate_windows_key_spec(self.server.cua, key_spec_pre)
                    if not key_ok_pre:
                        entry = {"type": "key", "key": key_spec_pre, "ok": False, "tier": "unknown_key"}
                        if key_err_pre:
                            entry["detail"] = key_err_pre
                        if not self.record(entry, step_idx):
                            break
                        continue
                if not self.ensure_pid_lock():
                    if not self.record({"type": kind or "?", "ok": False, "tier": "pid_lock_timeout"}, step_idx):
                        break
                    continue

            if kind == "key":
                if not self._handle_key(step, step_idx, next_kind):
                    break
                continue

            if self.cache_dirty and (query is not None or (eid is not None and self.server.cache.lookup(self.wid, eid=str(eid)) is None)):
                self.server._walk_and_cache(self.win_info, preserve_ids=True)
                self.cache_dirty = False

            matched = self.server.cache.lookup(
                self.wid,
                eid=str(eid) if eid is not None else None,
                query=str(query) if query is not None else None,
                role=str(role) if role is not None else None,
                nth=nth,
            )
            has_explicit_coords = step.get("x") is not None and step.get("y") is not None
            has_selector = (eid is not None and str(eid).strip() != "") or (query is not None and str(query).strip() != "")
            targeted_kinds = {"click", "ax_action", "type", "set_value", "hover", "move", "select", "select_file", "annotate"}
            if matched is None and has_selector and not has_explicit_coords and (kind in targeted_kinds or kind == "scroll_to"):
                wait_budget_ms = resolve_target_wait_budget_ms(explicit_wait_for_ms, self.had_mutating_step, is_optional)
                if wait_budget_ms > 0:
                    self.release_batch_fg()
                    self.release_pid_lock()
                    wait_deadline = time.monotonic() + (wait_budget_ms / 1000.0)
                    poll_iter = 0
                    while time.monotonic() < wait_deadline:
                        poll_iter += 1
                        slice_s = 0.045 if poll_iter <= 3 else (0.080 if poll_iter <= 8 else 0.120)
                        rem_s = wait_deadline - time.monotonic()
                        if rem_s > 0.001:
                            time.sleep(min(slice_s, rem_s))
                        self.server._walk_and_cache(self.win_info, preserve_ids=True)
                        self.cache_dirty = False
                        self.ax_fresh = True
                        matched = self.server.cache.lookup(
                            self.wid,
                            eid=str(eid) if eid is not None else None,
                            query=str(query) if query is not None else None,
                            role=str(role) if role is not None else None,
                            nth=nth,
                        )
                        if matched is not None:
                            break
                    if matched is not None and needs_pid_lock:
                        if not self.ensure_pid_lock():
                            if not self.record({"type": kind or "?", "ok": False, "tier": "pid_lock_timeout"}, step_idx):
                                break
                            continue

            rx = int(round(float(step["x"]) * self.inv_sx)) if step.get("x") is not None else None
            ry = int(round(float(step["y"]) * self.inv_sy)) if step.get("y") is not None else None
            if (rx is None or ry is None) and matched is not None:
                rx, ry = matched["center"]
                if self.cache_dirty:
                    rx, ry = self.refresh_live_bounds(matched, rx, ry)

            if kind in targeted_kinds and (
                (has_selector and matched is None and not has_explicit_coords)
                or (kind in {"click", "ax_action", "select"} and matched is None and not has_explicit_coords)
            ):
                if is_optional:
                    opt_log: dict[str, Any] = {"type": kind, "ok": True, "tier": "optional_not_found"}
                    if query and str(query).strip():
                        opt_log["detail"] = f"query={str(query).strip()}"
                    elif eid and str(eid).strip():
                        opt_log["detail"] = f"id={str(eid).strip()}"
                    if not self.record(opt_log, step_idx):
                        break
                    continue
                miss_log: dict[str, Any] = {"type": kind, "ok": False, "tier": "target_not_found"}
                if query and str(query).strip() and hasattr(self.server.cache, "closest_matches"):
                    near = self.server.cache.closest_matches(
                        self.wid, str(query), role=str(role) if role is not None else None, limit=3
                    )
                    if near:
                        miss_log["detail"] = f'closest=[{", ".join(near)}]'
                if not self.record(miss_log, step_idx):
                    break
                continue

            if kind == "scroll_to":
                if not self._handle_scroll_to(step, step_idx, eid, query, role, nth, matched, is_optional=is_optional):
                    break
            elif kind == "select_file":
                if not self._handle_select_file(step, step_idx, matched, rx, ry):
                    break
            elif kind == "select":
                if not self._handle_select(step, step_idx, matched, rx, ry, is_optional=is_optional):
                    break
            elif kind in {"hover", "move"}:
                if not self._handle_hover(step, step_idx, kind, rx, ry):
                    break
            elif kind in {"click", "ax_action"}:
                if not self._handle_click(step, step_idx, kind, next_kind, matched, rx, ry, has_explicit_coords):
                    break
            elif kind in {"type", "set_value"}:
                if not self._handle_type(step, step_idx, kind, next_kind, matched, rx, ry):
                    break
            elif kind == "scroll":
                if not self._handle_scroll(step, step_idx, matched, rx, ry):
                    break
            elif kind in {"drag", "stroke", "path"}:
                if not self._handle_drag_or_stroke(step, step_idx, kind, is_optional=is_optional):
                    break
            elif kind == "capture":
                if not self._handle_capture(step, step_idx):
                    break
            elif kind == "annotate":
                if not self._handle_annotate(step, step_idx, matched, rx, ry):
                    break
            else:
                if not self.record({"type": kind or "?", "ok": False, "error": "unsupported action", "tier": "unsupported"}, step_idx):
                    break

        self.release_batch_fg(restore_focus_and_cursor=True)
        return (self.logs, self.captures, self.ax_fresh)

    def _handle_wait_ms(self, step: dict[str, Any], step_idx: int) -> bool:
        self.ax_fresh = False
        ms = max(10, min(5000, int(step.get("ms") or 200)))
        if self.batch_fg["active"]:
            if ms > 1500 or not should_hold_foreground_after_step(self.actions, step_idx, self.allow_activate):
                self.release_batch_fg()
        elif ms > 250:
            self.release_pid_lock()
        time.sleep(ms / 1000.0)
        return self.record({"type": "wait_ms", "ms": ms, "ok": True, "tier": "timer"}, step_idx)

    def _handle_wait_text_or_gone(
        self, step: dict[str, Any], step_idx: int, kind: str, query: Any, role: Any, is_optional: bool = False
    ) -> bool:
        self.release_batch_fg()
        self.release_pid_lock()
        target_q = str(query or step.get("text") or step.get("value") or "").strip()
        if not target_q:
            return self.record({"type": kind, "query": "", "ok": False, "tier": "missing_query"}, step_idx)
        raw_t = step.get("timeout_ms") if step.get("timeout_ms") is not None else step.get("ms")
        timeout_ms = max(100, min(8000, int(raw_t if raw_t is not None else 2500)))
        deadline = time.monotonic() + (timeout_ms / 1000.0)
        satisfied = False
        poll_iter = 0
        while True:
            self.server._walk_and_cache(self.win_info, preserve_ids=True)
            exists = self.server.cache.lookup(self.wid, query=target_q, role=role) is not None
            if (kind == "wait_text" and exists) or (kind == "wait_gone" and not exists):
                satisfied = True
                break
            if time.monotonic() >= deadline:
                break
            poll_iter += 1
            time.sleep(0.08 if poll_iter <= 3 else (0.14 if poll_iter <= 8 else 0.22))
        self.cache_dirty = False
        self.ax_fresh = True
        if not satisfied and is_optional:
            return self.record({"type": kind, "query": target_q, "ok": True, "tier": "optional_timeout"}, step_idx)
        return self.record({"type": kind, "query": target_q, "ok": satisfied, "tier": "uia_poll"}, step_idx)

    def _handle_wait_change(self, step: dict[str, Any], step_idx: int, is_optional: bool = False) -> bool:
        self.release_batch_fg()
        self.release_pid_lock()
        raw_t = step.get("timeout_ms") if step.get("timeout_ms") is not None else step.get("ms")
        timeout_ms = max(100, min(8000, int(raw_t if raw_t is not None else 2500)))
        base_sig = [
            (e.get("id"), e.get("role"), e.get("label"), e.get("value"), e.get("selected"))
            for e in self.server.cache.get_entries(self.wid)
        ]
        deadline = time.monotonic() + (timeout_ms / 1000.0)
        changed = False
        poll_iter = 0
        while True:
            cur_entries = self.server._walk_and_cache(self.win_info, preserve_ids=True)
            cur_sig = [(e.get("id"), e.get("role"), e.get("label"), e.get("value"), e.get("selected")) for e in cur_entries]
            if cur_sig != base_sig:
                changed = True
                break
            if time.monotonic() >= deadline:
                break
            poll_iter += 1
            time.sleep(0.08 if poll_iter <= 3 else (0.14 if poll_iter <= 8 else 0.22))
        self.cache_dirty = False
        self.ax_fresh = True
        if not changed and is_optional:
            return self.record({"type": "wait_change", "ok": True, "tier": "optional_timeout"}, step_idx)
        return self.record({"type": "wait_change", "ok": changed, "tier": "uia_poll"}, step_idx)

    def _handle_key(self, step: dict[str, Any], step_idx: int, next_kind: str) -> bool:
        key_spec = str(step.get("value") or step.get("key") or "")
        explicit_fg = bool(step.get("foreground", False))
        hold_ms = max(0, min(3000, int(step.get("hold_ms") or 0)))
        key_ok, key_err_detail = _validate_windows_key_spec(self.server.cua, key_spec)
        if not key_ok:
            entry = {"type": "key", "key": key_spec, "ok": False, "tier": "unknown_key"}
            if key_err_detail:
                entry["detail"] = key_err_detail
            return self.record(entry, step_idx)
        ok = False
        tier = "tier3_win32_key"
        if (explicit_fg or self.batch_fg["active"]) and self.allow_activate:
            hold_after = should_hold_foreground_after_step(self.actions, step_idx, self.allow_activate)

            def _fg_key() -> bool:
                try:
                    return sendinput_key_chord(self.server.cua, key_spec, hold_ms=hold_ms)
                except Exception:
                    return False

            ok, aborted, locked_out = self.run_in_batch_fg(hold_after, _fg_key)
            tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground")
        elif _same_pid_other_window_yield(self.server.cua, self.wid, self.pid, self.focus_guard) or not wait_for_keyboard_idle(self.server.cua):
            ok = False
            tier = "yielded_user_active"
        else:
            prev_fg, start_pos = self.focus_guard.capture_before(self.wid, self.server.cua, target_pid=self.pid)
            try:
                k_payload: dict[str, Any] = {"type": "key", "key": key_spec}
                if hold_ms > 0:
                    k_payload["hold_ms"] = hold_ms
                self.server.cua.dispatch_window_action(self.wid, k_payload)
                ok = True
            except ValueError:
                ok = False
                tier = "unknown_key"
            except Exception:
                ok = False
            self.focus_guard.restore_if_stolen(prev_fg, start_pos, self.wid, self.pid, self.server.cua)
        if ok:
            self.cache_dirty = True
            self.ax_fresh = False
            if "+" in key_spec and next_kind and next_kind != "wait_ms":
                time.sleep(0.10)
        return self.record({"type": "key", "key": key_spec, "ok": ok, "tier": tier}, step_idx)

    def _handle_scroll_to(
        self,
        step: dict[str, Any],
        step_idx: int,
        eid: Any,
        query: Any,
        role: Any,
        nth: int,
        matched: dict[str, Any] | None,
        is_optional: bool = False,
    ) -> bool:
        target_q = str(query or step.get("text") or step.get("value") or "").strip()
        if not target_q and matched is None:
            return self.record({"type": "scroll_to", "ok": False, "tier": "missing_query"}, step_idx)
        if matched is None:
            self.server._walk_and_cache(self.win_info, preserve_ids=True)
            matched = self.server.cache.lookup(
                self.wid,
                eid=str(eid) if eid is not None else None,
                query=target_q,
                role=str(role) if role is not None else None,
                nth=nth,
            )
        if matched is not None:
            if self.server.uia.is_supported():
                u_st = _uia_act_compat(
                    self.server.uia,
                    self.wid,
                    matched,
                    "ax_action",
                    action="AXScrollToVisible",
                    root_origin=self.root_origin,
                )
                rx_now, ry_now = _update_center_from_bounds(u_st.get("bounds"), matched["center"][0], matched["center"][1])
            else:
                rx_now, ry_now = matched["center"]
            cx_out = int(round((rx_now or 0) / self.inv_sx)) if self.inv_sx > 0 else (rx_now or 0)
            cy_out = int(round((ry_now or 0) / self.inv_sy)) if self.inv_sy > 0 else (ry_now or 0)
            return self.record(
                {"type": "scroll_to", "ok": True, "tier": "tier1_uia_scroll_to", "detail": f'{matched["id"]} @{cx_out},{cy_out}'},
                step_idx,
            )
        if target_q and self.server.uia.is_supported() and hasattr(self.server.uia, "scroll_to"):
            u_off = self.server.uia.scroll_to(
                self.wid,
                self.bounds,
                target_q,
                role=str(role) if role is not None else None,
                nth=nth,
            )
            u_tier = str(u_off.get("tier") or "")
            if u_off.get("ok"):
                self.server._walk_and_cache(self.win_info, preserve_ids=True)
                self.cache_dirty = False
                self.ax_fresh = True
                refreshed = self.server.cache.lookup(
                    self.wid,
                    eid=str(eid) if eid is not None else None,
                    query=target_q,
                    role=str(role) if role is not None else None,
                    nth=nth,
                )
                rx_now, ry_now = _update_center_from_bounds(
                    u_off.get("bounds"),
                    refreshed["center"][0] if refreshed else 0,
                    refreshed["center"][1] if refreshed else 0,
                )
                if refreshed is not None:
                    rx_now, ry_now = refreshed["center"]
                cx_out = int(round((rx_now or 0) / self.inv_sx)) if self.inv_sx > 0 else (rx_now or 0)
                cy_out = int(round((ry_now or 0) / self.inv_sy)) if self.inv_sy > 0 else (ry_now or 0)
                id_prefix = f'{refreshed["id"]} ' if refreshed is not None else "now "
                return self.record(
                    {"type": "scroll_to", "ok": True, "tier": u_tier or "tier1_uia_scroll_to", "detail": f"{id_prefix}@{cx_out},{cy_out}"},
                    step_idx,
                )
            off_dir = str(u_off.get("direction") or "")
            if u_tier == "scroll_to_no_move" and off_dir in {"below", "above"}:
                step_dy = -8 if off_dir == "below" else 8
                for _ in range(4):
                    try:
                        win32_background_scroll(self.server.cua, self.wid, self.win_w // 2, self.win_h // 2, step_dy, 0)
                    except Exception:
                        break
                    time.sleep(0.085)
                    self.server._walk_and_cache(self.win_info, preserve_ids=True)
                    found_now = self.server.cache.lookup(
                        self.wid,
                        eid=str(eid) if eid is not None else None,
                        query=target_q,
                        role=str(role) if role is not None else None,
                        nth=nth,
                    )
                    if found_now is not None:
                        self.cache_dirty = False
                        self.ax_fresh = True
                        cx_out = int(round(found_now["center"][0] / self.inv_sx)) if self.inv_sx > 0 else found_now["center"][0]
                        cy_out = int(round(found_now["center"][1] / self.inv_sy)) if self.inv_sy > 0 else found_now["center"][1]
                        return self.record(
                            {"type": "scroll_to", "ok": True, "tier": "tier3_bg_scroll_to", "detail": f'{found_now["id"]} @{cx_out},{cy_out}'},
                            step_idx,
                        )
                return self.record(
                    {"type": "scroll_to", "ok": False, "tier": "scroll_to_no_move", "detail": f"still {off_dir}"},
                    step_idx,
                )
        if is_optional:
            return self.record(
                {"type": "scroll_to", "ok": True, "tier": "optional_not_found", "detail": f"query={target_q}" if target_q else ""},
                step_idx,
            )
        miss_log: dict[str, Any] = {"type": "scroll_to", "ok": False, "tier": "target_not_found"}
        if target_q and hasattr(self.server.cache, "closest_matches"):
            near = self.server.cache.closest_matches(
                self.wid, target_q, role=str(role) if role is not None else None, limit=3
            )
            if near:
                miss_log["detail"] = f'closest=[{", ".join(near)}]'
        return self.record(miss_log, step_idx)

    def _handle_select_file(
        self,
        step: dict[str, Any],
        step_idx: int,
        matched: dict[str, Any] | None,
        rx: int | None,
        ry: int | None,
    ) -> bool:
        self.ax_fresh = False
        raw_path = str(step.get("path") or step.get("value") or "").strip()
        if not raw_path:
            return self.record({"type": "select_file", "ok": False, "tier": "missing_path"}, step_idx)
        try:
            resolved = Path(raw_path).expanduser().resolve(strict=True)
        except OSError:
            resolved = None
        if resolved is None or not resolved.is_file():
            return self.record({"type": "select_file", "path": raw_path, "ok": False, "tier": "file_not_found"}, step_idx)
        self.release_pid_lock()
        sf_hid_lock = self.coord.acquire_hid_lock(timeout_s=15.0) if self.coord is not None else None
        if self.coord is not None and sf_hid_lock is None:
            return self.record({"type": "select_file", "path": str(resolved), "ok": False, "tier": "hid_lock_timeout"}, step_idx)
        sf_pid_lock = self.coord.acquire_pid_lock(self.pid, timeout_s=15.0) if self.coord is not None else None
        if self.coord is not None and sf_pid_lock is None:
            if sf_hid_lock is not None:
                sf_hid_lock.unlock()
            return self.record({"type": "select_file", "path": str(resolved), "ok": False, "tier": "pid_lock_timeout"}, step_idx)
        sf_err_detail: str | None = None
        try:
            if _same_pid_other_window_yield(self.server.cua, self.wid, self.pid, self.focus_guard):
                sf_ok, sf_tier = False, "yielded_user_active"
            else:
                prev_fg, start_pos = self.focus_guard.capture_before(self.wid, self.server.cua, target_pid=self.pid)
                if matched is not None or (rx is not None and ry is not None):
                    self.notify_overlay(rx, ry, click=True)
                    trig_ok = False
                    if matched is not None and self.server.uia.is_supported():
                        trig_ok, _ = self.server.uia.act(
                            self.wid, eid=_uia_eid(matched), runtime_id=matched.get("runtime_id"), kind="click"
                        )
                    if not trig_ok and rx is not None and ry is not None:
                        try:
                            self.server.cua.dispatch_window_action(
                                self.wid, {"type": "click", "x": int(rx), "y": int(ry), "button": "left", "double": False}
                            )
                            trig_ok = True
                        except Exception:
                            trig_ok = False
                    if trig_ok:
                        time.sleep(0.45)
                try:
                    sf_res = self.server.cua.select_file_in_dialog(self.wid, str(resolved))
                    if isinstance(sf_res, dict) and sf_res.get("dialog_closed") is False:
                        sf_ok, sf_tier = False, "select_file_dialog_still_open"
                    else:
                        sf_ok, sf_tier = True, "tier1_select_file"
                        self.cache_dirty = True
                except Exception as exc:
                    sf_ok, sf_tier = False, "select_file_failed"
                    sf_err_detail = str(exc)[:120]
                finally:
                    self.focus_guard.restore_if_stolen(prev_fg, start_pos, self.wid, self.pid, self.server.cua)
        finally:
            if sf_pid_lock is not None:
                sf_pid_lock.unlock()
            if sf_hid_lock is not None:
                sf_hid_lock.unlock()
        sf_entry: dict[str, Any] = {"type": "select_file", "path": str(resolved), "ok": sf_ok, "tier": sf_tier}
        if sf_err_detail:
            sf_entry["detail"] = sf_err_detail
        return self.record(sf_entry, step_idx)

    def _handle_select(
        self,
        step: dict[str, Any],
        step_idx: int,
        matched: dict[str, Any] | None,
        rx: int | None,
        ry: int | None,
        is_optional: bool = False,
    ) -> bool:
        option_q = str(step.get("option") or step.get("value") or step.get("text") or "").strip()
        if not option_q:
            return self.record({"type": "select", "ok": False, "tier": "missing_option"}, step_idx)
        if matched is not None and str(matched.get("value") or "").strip().lower() == option_q.lower():
            return self.record({"type": "select", "option": option_q, "ok": True, "tier": "already_selected"}, step_idx)
        if _same_pid_other_window_yield(self.server.cua, self.wid, self.pid, self.focus_guard):
            return self.record({"type": "select", "option": option_q, "ok": False, "tier": "yielded_user_active"}, step_idx)

        prev_fg, start_pos = self.focus_guard.capture_before(self.wid, self.server.cua, target_pid=self.pid)
        self.notify_overlay(rx, ry, click=True)
        opened = False
        if matched is not None and self.server.uia.is_supported():
            u_open = _uia_act_compat(
                self.server.uia, self.wid, matched, kind="click", action="AXPress", root_origin=self.root_origin
            )
            rx, ry = _update_center_from_bounds(u_open.get("bounds"), rx, ry)
            opened = bool(u_open.get("ok"))
        if not opened and rx is not None and ry is not None:
            try:
                win32_background_click(self.server.cua, self.wid, int(rx), int(ry), "left", False, [])
                opened = True
            except Exception:
                opened = False
        if not opened:
            self.focus_guard.restore_if_stolen(prev_fg, start_pos, self.wid, self.pid, self.server.cua)
            return self.record({"type": "select", "option": option_q, "ok": False, "tier": "select_open_failed"}, step_idx)

        raw_t = step.get("timeout_ms") if step.get("timeout_ms") is not None else step.get("ms")
        timeout_ms = max(100, min(8000, int(raw_t if raw_t is not None else 2000)))
        deadline = time.monotonic() + (timeout_ms / 1000.0)
        trig_rid = str(matched.get("runtime_id") or "") if matched is not None else ""
        trig_bounds = matched.get("bounds") if matched is not None else None
        trig_role = str(matched.get("norm_role") or "") if matched is not None else ""
        opt_match: dict[str, Any] | None = None
        opt_needle = option_q.lower()
        while True:
            cur_entries = self.server._walk_and_cache(self.win_info, preserve_ids=True)
            best_score = 0
            for cand in cur_entries:
                if cand.get("is_tab"):
                    continue
                if trig_rid and cand.get("runtime_id") == trig_rid:
                    continue
                if trig_bounds and cand.get("bounds"):
                    cb = cand["bounds"]
                    if (
                        abs(cb[0] - trig_bounds[0]) <= 4
                        and abs(cb[1] - trig_bounds[1]) <= 4
                        and abs(cb[2] - trig_bounds[2]) <= 4
                        and abs(cb[3] - trig_bounds[3]) <= 4
                        and str(cand.get("norm_role") or "") in {trig_role, "combobox"}
                    ):
                        continue
                lbl = str(cand.get("label") or "").strip().lower()
                val = str(cand.get("value") or "").strip().lower()
                if lbl == opt_needle or val == opt_needle:
                    score = 100
                elif opt_needle in lbl or opt_needle in val:
                    score = 60
                else:
                    continue
                if cand.get("norm_role") in {"menuitem", "listitem", "treeitem", "dataitem"}:
                    score += 20
                if score > best_score:
                    best_score = score
                    opt_match = cand
            if opt_match is not None or time.monotonic() >= deadline:
                break
            time.sleep(0.06)

        if opt_match is None:
            try:
                self.server.cua.dispatch_window_action(self.wid, {"type": "key", "key": "escape"})
            except Exception:
                pass
            self.focus_guard.restore_if_stolen(prev_fg, start_pos, self.wid, self.pid, self.server.cua)
            self.cache_dirty = True
            self.ax_fresh = False
            if is_optional:
                return self.record({"type": "select", "option": option_q, "ok": True, "tier": "optional_not_found"}, step_idx)
            return self.record({"type": "select", "option": option_q, "ok": False, "tier": "option_not_found"}, step_idx)

        ox, oy = opt_match["center"]
        self.notify_overlay(ox, oy, click=True)
        picked = False
        pick_tier = "tier1_uia_select"
        if self.server.uia.is_supported():
            u_pick = _uia_act_compat(
                self.server.uia, self.wid, opt_match, kind="click", action="AXPress", root_origin=self.root_origin
            )
            picked = bool(u_pick.get("ok"))
        if not picked:
            try:
                win32_background_click(self.server.cua, self.wid, int(ox), int(oy), "left", False, [])
                picked = True
                pick_tier = "tier3_win32_select"
            except Exception:
                picked = False
        self.focus_guard.restore_if_stolen(prev_fg, start_pos, self.wid, self.pid, self.server.cua)
        if picked:
            self.cache_dirty = True
            self.ax_fresh = False
        return self.record({"type": "select", "option": option_q, "ok": picked, "tier": pick_tier}, step_idx)

    def _handle_hover(self, step: dict[str, Any], step_idx: int, kind: str, rx: int | None, ry: int | None) -> bool:
        self.ax_fresh = False
        hx = int(rx if rx is not None else (self.win_w // 2))
        hy = int(ry if ry is not None else (self.win_h // 2))
        explicit_fg = bool(step.get("foreground", False))
        self.notify_overlay(hx, hy, click=False)
        ok = False
        tier = "tier3_win32_hover"
        if explicit_fg and self.allow_activate:
            hold_after = should_hold_foreground_after_step(self.actions, step_idx, self.allow_activate)
            ok, aborted, locked_out = self.run_in_batch_fg(
                hold_after,
                lambda: (
                    getattr(self.server.cua, "set_cursor_pos", lambda _p: None)((self.root_x + hx, self.root_y + hy)) is None
                    and win32_background_hover(self.server.cua, self.wid, hx, hy)
                ),
            )
            tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_hover")
        else:
            try:
                ok = win32_background_hover(self.server.cua, self.wid, hx, hy)
            except Exception:
                ok = False
        return self.record({"type": kind, "ok": ok, "tier": tier}, step_idx)

    def _handle_click(
        self,
        step: dict[str, Any],
        step_idx: int,
        kind: str,
        next_kind: str,
        matched: dict[str, Any] | None,
        rx: int | None,
        ry: int | None,
        has_explicit_coords: bool,
    ) -> bool:
        button = str(step.get("button") or "left").lower()
        double = bool(step.get("double", False))
        explicit_fg = bool(step.get("foreground", False))
        modifiers = parse_modifiers(step)
        act_name = str(step.get("action") or "AXPress")
        is_toggle_or_tab = _is_toggle_or_tab(matched)
        cached_entries = self.server.cache.get_entries(self.wid)
        is_visual_canvas = len(cached_entries) < 3
        app_low = str(self.win_info.get("app") or "").strip().lower()
        is_browser_window = app_low in _KNOWN_BROWSER_APPS or any(bool(e.get("in_web_content")) for e in cached_entries)
        is_coord_canvas_click = is_visual_canvas or (not is_browser_window and matched is None and has_explicit_coords)
        ok = False
        tier = "none"

        if (
            kind == "click"
            and not explicit_fg
            and not modifiers
            and button == "left"
            and not double
            and matched is not None
            and matched.get("is_tab")
            and matched.get("selected")
            and not hasattr(self.server.uia, "act_detailed")
        ):
            ok = True
            tier = "already_selected"

        before_title = (
            _fresh_title(self.server, self.wid, str(self.win_info.get("title") or ""))
            if (not ok and is_toggle_or_tab)
            else str(self.win_info.get("title") or "")
        )
        prev_fg, start_pos = self.focus_guard.capture_before(self.wid, self.server.cua, target_pid=self.pid)
        used_fg = False

        if not ok and not explicit_fg and not modifiers and matched is not None and button == "left" and not double:
            if act_name == "AXScrollToVisible" or self.server.uia.is_supported():
                u_res = _uia_act_compat(
                    self.server.uia,
                    self.wid,
                    matched,
                    kind="ax_action" if kind == "ax_action" else "click",
                    action=act_name,
                    root_origin=self.root_origin,
                )
                rx, ry = _update_center_from_bounds(u_res.get("bounds"), rx, ry)
                u_ok = bool(u_res.get("ok"))
                u_tier = str(u_res.get("tier") or "uia")
                if u_tier == "already_selected" and u_ok:
                    ok = True
                    tier = "already_selected"
                elif u_ok:
                    self.notify_overlay(rx, ry, click=True)
                    if u_res.get("is_toggle_or_tab") and kind == "click":
                        before_sel = (
                            bool(u_res.get("before_selected"))
                            if "before_selected" in u_res
                            else bool(matched.get("selected"))
                        )
                        if u_res.get("changed") or _verify_toggle_or_tab(
                            self.server, self.wid, matched, self.root_origin, before_sel, before_title, timeout_s=0.12
                        ):
                            ok = True
                            tier = f"{u_tier}_verified"
                    else:
                        ok = True
                        tier = u_tier

        if not ok and not explicit_fg and rx is not None and ry is not None:
            if _same_pid_other_window_yield(self.server.cua, self.wid, self.pid, self.focus_guard):
                ok = False
                tier = "yielded_user_active"
            else:
                self.notify_overlay(rx, ry, click=True)
                before_sig = quick_visual_digest(self.server.cua, self.wid) if (self.allow_activate and is_coord_canvas_click) else None
                live_before_sel = bool(matched.get("selected")) if matched is not None else False
                if is_toggle_or_tab and matched is not None and is_live_win32() and hasattr(self.server.uia, "act_detailed") and self.server.uia.is_supported():
                    pre_st = self.server.uia.act_detailed(
                        self.wid, eid=_uia_eid(matched), runtime_id=matched.get("runtime_id"), kind="read_state", root_origin=self.root_origin
                    )
                    if pre_st.get("ok"):
                        live_before_sel = bool(pre_st.get("selected"))
                try:
                    win32_background_click(self.server.cua, self.wid, int(rx), int(ry), button, double, modifiers)
                    ok = True
                    tier = "tier3_win32_msg"
                except Exception:
                    ok = False

                if ok and is_toggle_or_tab and hasattr(self.server.uia, "act_detailed") and self.server.uia.is_supported():
                    if _verify_toggle_or_tab(
                        self.server, self.wid, matched, self.root_origin, live_before_sel, before_title, timeout_s=0.16
                    ):
                        tier = "tier3_win32_verified"
                    else:
                        ok = False
                        tier = "tier3_win32_unverified"

                if self.allow_activate and is_coord_canvas_click and (not ok or before_sig is not None):
                    need_escalate = not ok
                    if ok and before_sig is not None and tier != "tier3_win32_verified":
                        time.sleep(0.08)
                        after_sig = quick_visual_digest(self.server.cua, self.wid)
                        need_escalate = after_sig is not None and after_sig == before_sig
                    if need_escalate:
                        if is_user_hid_active(self.server.cua):
                            ok = False
                            tier = "aborted_user_active"
                        elif modifiers and is_live_win32():
                            used_fg = True
                            self.release_pid_lock()
                            ok, aborted, locked_out = run_tier4_foreground_assist(
                                self.server.cua,
                                self.wid,
                                self.focus_guard,
                                lambda: sendinput_click(self.root_x + int(rx), self.root_y + int(ry), button, double, modifiers),
                                coordinator=self.coord,
                                target_pid=self.pid,
                            )
                            tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground")
                        else:
                            cua_step = {"type": "click", "x": int(rx), "y": int(ry), "button": button, "double": double}
                            self.release_pid_lock()
                            mh_hid = self.coord.acquire_hid_lock(timeout_s=15.0) if self.coord is not None else None
                            mh_pid = None
                            if self.coord is not None and mh_hid is None:
                                ok = False
                                tier = "hid_lock_timeout"
                            else:
                                try:
                                    if self.coord is not None:
                                        mh_pid = self.coord.acquire_pid_lock(self.pid, timeout_s=15.0)
                                    if self.coord is not None and mh_pid is None:
                                        ok = False
                                        tier = "pid_lock_timeout"
                                    else:
                                        try:
                                            if self.server.cua._windows_cursor_micro_hop(self.wid, cua_step):
                                                ok = True
                                                tier = "tier4_micro_hop"
                                        except Exception:
                                            pass
                                finally:
                                    if mh_pid is not None:
                                        mh_pid.unlock()
                                    if mh_hid is not None:
                                        mh_hid.unlock()

        elif explicit_fg and self.allow_activate and rx is not None and ry is not None:
            self.notify_overlay(rx, ry, click=True)
            used_fg = True
            hold_after = should_hold_foreground_after_step(self.actions, step_idx, self.allow_activate)
            ok, aborted, locked_out = self.run_in_batch_fg(
                hold_after,
                lambda: sendinput_click(self.root_x + int(rx), self.root_y + int(ry), button, double, modifiers),
            )
            tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground")

        if not used_fg and tier not in {"already_selected", "yielded_user_active"}:
            self.focus_guard.restore_if_stolen(prev_fg, start_pos, self.wid, self.pid, self.server.cua)
        if ok and tier != "already_selected":
            self.cache_dirty = True
            self.ax_fresh = False
            if next_kind and next_kind != "wait_ms":
                time.sleep(0.10)
        return self.record({"type": kind, "ok": ok, "tier": tier}, step_idx)

    def _poll_uia_readback(
        self, matched: dict[str, Any], expected: str, appended: bool, max_polls: int
    ) -> tuple[bool, str, bool]:
        last_rb = ""
        is_secret = False
        for _ in range(max_polls):
            st = self.server.uia.act_detailed(
                self.wid,
                eid=_uia_eid(matched),
                runtime_id=matched.get("runtime_id"),
                kind="read_state",
                root_origin=self.root_origin,
            )
            if st.get("ok"):
                last_rb = str(st.get("value") or "")
                is_secret = bool(st.get("is_password"))
                if text_value_matches(last_rb, expected, appended=appended) or (is_secret and st.get("focused")):
                    return (True, last_rb, is_secret)
            time.sleep(0.025)
        return (False, last_rb, is_secret)

    def _handle_type(
        self,
        step: dict[str, Any],
        step_idx: int,
        kind: str,
        next_kind: str,
        matched: dict[str, Any] | None,
        rx: int | None,
        ry: int | None,
    ) -> bool:
        text_val = str(step.get("value") if step.get("value") is not None else (step.get("text") or ""))
        submit = bool(step.get("submit", False))
        should_append = bool(step.get("append", False))
        should_clear = bool(step.get("clear", not should_append))
        explicit_fg = bool(step.get("foreground", False))
        shift_enter_newlines = bool(step.get("shift_enter_newlines", False))
        ok = False
        tier = "none"
        step_detail: str | None = None
        prev_fg, start_pos = self.focus_guard.capture_before(self.wid, self.server.cua, target_pid=self.pid)
        used_fg = False

        can_verify_uia = (
            matched is not None
            and is_live_win32()
            and hasattr(self.server.uia, "act_detailed")
            and self.server.uia.is_supported()
        )

        if explicit_fg and self.allow_activate:
            self.notify_overlay(rx, ry, click=True)
            used_fg = True
            hold_after = should_hold_foreground_after_step(self.actions, step_idx, self.allow_activate)
            fg_readback_box: list[Any] = [None, "", False]

            def _fg_type() -> bool:
                if rx is not None and ry is not None:
                    sendinput_click(self.root_x + int(rx), self.root_y + int(ry), "left", False, [])
                    time.sleep(0.04)
                if should_clear:
                    sendinput_key_chord(self.server.cua, "ctrl+a")
                    time.sleep(0.025)
                    sendinput_key_chord(self.server.cua, "backspace")
                    time.sleep(0.025)
                typed = sendinput_unicode_text(text_val, shift_enter_newlines=shift_enter_newlines)
                if not typed:
                    return False
                if can_verify_uia and matched is not None:
                    fg_ver, fg_rb, fg_secret = self._poll_uia_readback(
                        matched, text_val, should_append, 6 if len(text_val) > 200 else 4
                    )
                    fg_readback_box[0] = fg_ver
                    fg_readback_box[1] = fg_rb
                    fg_readback_box[2] = fg_secret
                    if not fg_ver and not (submit and fg_secret):
                        return False
                if submit:
                    time.sleep(0.05)
                    sendinput_key_chord(self.server.cua, "return")
                return True

            ok, aborted, locked_out = self.run_in_batch_fg(hold_after, _fg_type)
            if locked_out:
                tier = "hid_lock_timeout"
            elif aborted:
                tier = "aborted_user_active"
            elif fg_readback_box[0] is True:
                tier = "tier4_foreground_type_verified"
            elif fg_readback_box[0] is False:
                ok = False
                tier = "tier4_type_mismatch"
                step_detail = describe_text_mismatch(fg_readback_box[1], text_val, is_secret=bool(fg_readback_box[2]))
            else:
                tier = "tier4_foreground_type"

        allow_direct_uia_set = (
            not ok
            and not explicit_fg
            and should_clear
            and not should_append
            and not (shift_enter_newlines and "\n" in text_val)
            and matched is not None
            and ((kind == "set_value") or not bool(matched.get("in_web_content", False)))
            and self.server.uia.is_supported()
        )
        if allow_direct_uia_set and matched is not None:
            u_res = _uia_act_compat(
                self.server.uia, self.wid, matched, kind="set_value", value=text_val, root_origin=self.root_origin
            )
            rx, ry = _update_center_from_bounds(u_res.get("bounds"), rx, ry)
            if u_res.get("ok"):
                rb = u_res.get("readback")
                if rb is None or u_res.get("is_password") or text_value_matches(str(rb), text_val, appended=False):
                    self.notify_overlay(rx, ry, click=True)
                    ok = True
                    tier = str(u_res.get("tier") or "tier1_uia_value")
                    if submit:
                        time.sleep(0.045)
                        try:
                            key_payload: dict[str, Any] = {"type": "key", "key": "return"}
                            if rx is not None and ry is not None:
                                key_payload["x"] = int(rx)
                                key_payload["y"] = int(ry)
                            self.server.cua.dispatch_window_action(self.wid, key_payload)
                        except Exception:
                            pass

        if not ok and not explicit_fg:
            if _same_pid_other_window_yield(self.server.cua, self.wid, self.pid, self.focus_guard) or not wait_for_keyboard_idle(self.server.cua):
                ok = False
                tier = "yielded_user_active"
            else:
                self.notify_overlay(rx, ry, click=True)
                before_val = str(matched.get("value") or "") if matched is not None else ""
                focus_blocked_clear = False
                already_clicked_focus = False
                if can_verify_uia and matched is not None and should_clear and rx is not None and ry is not None:
                    try:
                        win32_background_click(self.server.cua, self.wid, int(rx), int(ry), "left", False, [])
                        already_clicked_focus = True
                    except Exception:
                        pass
                    time.sleep(0.035)
                    st_pre = self.server.uia.act_detailed(
                        self.wid, eid=_uia_eid(matched), runtime_id=matched.get("runtime_id"), kind="read_state", root_origin=self.root_origin
                    )
                    if st_pre.get("ok"):
                        before_val = str(st_pre.get("value") or before_val)
                        if before_val and not st_pre.get("focused"):
                            focus_blocked_clear = True
                            ok = False
                            tier = "tier3_focus_failed"
                            step_detail = "field_not_focused"

                if not focus_blocked_clear:
                    defer_submit = bool(submit and can_verify_uia)
                    user_typed_during = False

                    def _dispatch_bg_type(
                        *,
                        tx: int | None,
                        ty: int | None,
                        do_clear: bool,
                        do_submit: bool,
                        chunk_sz: int = 16,
                        inter_s: float = 0.004,
                        do_click_focus: bool = True,
                        abort_on_typing: bool = True,
                    ) -> tuple[bool, bool]:
                        if win32_background_type is _ORIG_WIN32_BG_TYPE:
                            return win32_background_type_detailed(
                                self.server.cua,
                                self.wid,
                                tx,
                                ty,
                                text_val,
                                clear=do_clear,
                                submit=do_submit,
                                chunk_size=chunk_sz,
                                inter_chunk_s=inter_s,
                                shift_enter_newlines=shift_enter_newlines,
                                click_focus=do_click_focus,
                                abort_on_user_typing=abort_on_typing,
                            )
                        res_bool = bool(
                            win32_background_type(
                                self.server.cua,
                                self.wid,
                                tx,
                                ty,
                                text_val,
                                clear=do_clear,
                                submit=do_submit,
                                chunk_size=chunk_sz,
                                inter_chunk_s=inter_s,
                                shift_enter_newlines=shift_enter_newlines,
                                click_focus=do_click_focus,
                            )
                        )
                        return (res_bool, False)

                    try:
                        ok, user_typed_during = _dispatch_bg_type(
                            tx=rx,
                            ty=ry,
                            do_clear=should_clear,
                            do_submit=(submit and not defer_submit),
                            do_click_focus=(not already_clicked_focus),
                            abort_on_typing=not submit,
                        )
                        tier = "tier3_type_user_interfered" if (user_typed_during and not ok) else "tier3_win32_text"
                    except Exception:
                        ok = False

                    if user_typed_during and not ok and not submit and not should_append:
                        if wait_for_keyboard_idle(self.server.cua, min_idle_ms=450, max_wait_s=1.5):
                            rx, ry = self.refresh_live_bounds(matched, rx, ry)
                            try:
                                ok, user_typed_during = _dispatch_bg_type(
                                    tx=rx,
                                    ty=ry,
                                    do_clear=True,
                                    do_submit=False,
                                    chunk_sz=8,
                                    inter_s=0.010,
                                    do_click_focus=True,
                                    abort_on_typing=True,
                                )
                                tier = "tier3_type_user_interfered" if (user_typed_during and not ok) else "tier3_win32_text"
                            except Exception:
                                ok = False

                    if ok and can_verify_uia and matched is not None:
                        verified, last_val, is_secret = self._poll_uia_readback(
                            matched, text_val, should_append, 8 if len(text_val) > 200 else 5
                        )
                        is_likely_omnibox = (not bool(matched.get("in_web_content", False))) or text_val.strip().lower().startswith(
                            ("http://", "https://")
                        )
                        if defer_submit and not verified and is_likely_omnibox and not should_append and text_val.strip():
                            exp_low = text_val.strip().lower()
                            act_low = last_val.strip().lower()
                            if len(act_low) > len(exp_low) and act_low.startswith(exp_low):
                                try:
                                    self.server.cua.dispatch_window_action(self.wid, {"type": "key", "key": "backspace"})
                                    time.sleep(0.028)
                                    verified, last_val, is_secret = self._poll_uia_readback(matched, text_val, should_append, 4)
                                except Exception:
                                    pass
                        if not verified and not should_append:
                            rx, ry = self.refresh_live_bounds(matched, rx, ry)
                            try:
                                retry_ok, retry_interfered = _dispatch_bg_type(
                                    tx=rx,
                                    ty=ry,
                                    do_clear=True,
                                    do_submit=False,
                                    chunk_sz=8,
                                    inter_s=0.010,
                                    do_click_focus=True,
                                    abort_on_typing=not submit,
                                )
                                user_typed_during = user_typed_during or retry_interfered
                                if retry_ok:
                                    verified, last_val, is_secret = self._poll_uia_readback(
                                        matched, text_val, should_append, 8 if len(text_val) > 200 else 6
                                    )
                                    if defer_submit and not verified and is_likely_omnibox and text_val.strip():
                                        exp_low = text_val.strip().lower()
                                        act_low = last_val.strip().lower()
                                        if len(act_low) > len(exp_low) and act_low.startswith(exp_low):
                                            self.server.cua.dispatch_window_action(self.wid, {"type": "key", "key": "backspace"})
                                            time.sleep(0.028)
                                            verified, last_val, is_secret = self._poll_uia_readback(matched, text_val, should_append, 4)
                            except Exception:
                                pass
                        if defer_submit and (verified or is_secret):
                            time.sleep(0.035)
                            try:
                                key_payload = {"type": "key", "key": "return"}
                                if rx is not None and ry is not None:
                                    key_payload["x"] = int(rx)
                                    key_payload["y"] = int(ry)
                                self.server.cua.dispatch_window_action(self.wid, key_payload)
                            except Exception:
                                pass
                        if verified:
                            tier = "tier3_win32_type_verified"
                        elif not (submit and is_secret):
                            ok = False
                            if user_typed_during:
                                tier = "tier3_type_user_interfered"
                            else:
                                tier = (
                                    "tier3_type_truncated"
                                    if (last_val.strip() and last_val != before_val)
                                    else "tier3_type_unverified"
                                )
                            step_detail = describe_text_mismatch(last_val, text_val, is_secret=is_secret)
                    elif user_typed_during and not ok and can_verify_uia and matched is not None:
                        _, last_val, is_secret = self._poll_uia_readback(matched, text_val, should_append, 1)
                        step_detail = describe_text_mismatch(last_val, text_val, is_secret=is_secret)

        if not used_fg and tier != "yielded_user_active":
            self.focus_guard.restore_if_stolen(prev_fg, start_pos, self.wid, self.pid, self.server.cua)
        if ok:
            self.cache_dirty = True
            self.ax_fresh = False
            if next_kind and next_kind != "wait_ms":
                time.sleep(0.08)
        log_item: dict[str, Any] = {"type": kind, "ok": ok, "tier": tier}
        if step_detail:
            log_item["detail"] = step_detail
        return self.record(log_item, step_idx)

    def _handle_scroll(
        self,
        step: dict[str, Any],
        step_idx: int,
        matched: dict[str, Any] | None,
        rx: int | None,
        ry: int | None,
    ) -> bool:
        direction = str(step.get("direction") or "").strip().lower()
        amount = max(1, min(30, int(step.get("amount") or 3)))
        dy = int(step["delta"]) if step.get("delta") is not None else (int(step["dy"]) if step.get("dy") is not None else 0)
        dx = int(step["dx"]) if step.get("dx") is not None else 0
        if dy == 0 and dx == 0:
            if direction == "up":
                dy = amount * 2
            elif direction == "down":
                dy = -(amount * 2)
            elif direction == "left":
                dx = amount * 2
            elif direction == "right":
                dx = -(amount * 2)
            else:
                dy = -5
        cx = int(rx if rx is not None else (self.win_w // 2))
        cy = int(ry if ry is not None else (self.win_h // 2))
        explicit_fg = bool(step.get("foreground", False))
        self.notify_overlay(cx, cy, click=False)
        ok = False
        tier = "tier3_win32_scroll"
        prev_fg, start_pos = self.focus_guard.capture_before(self.wid, self.server.cua, target_pid=self.pid)
        used_fg = False

        if not explicit_fg and self.server.uia.is_supported() and hasattr(self.server.uia, "scroll"):
            s_ok, s_tier = self.server.uia.scroll(
                self.wid, self.bounds, self.root_x + cx, self.root_y + cy, dy, dx, eid=_uia_eid(matched) if matched else None
            )
            if s_ok:
                ok = True
                tier = s_tier
        if not ok and not explicit_fg:
            before_sig = quick_visual_digest(self.server.cua, self.wid) if self.allow_activate else None
            try:
                win32_background_scroll(self.server.cua, self.wid, cx, cy, dy, dx)
                ok = True
            except Exception:
                ok = False
            if ok and self.allow_activate and before_sig is not None:
                time.sleep(0.075)
                after_sig = quick_visual_digest(self.server.cua, self.wid)
                if after_sig is not None and after_sig == before_sig:
                    used_fg = True
                    self.release_pid_lock()
                    w_dy = lines_to_wheel_delta(dy)
                    w_dx = -lines_to_wheel_delta(dx)
                    ok, aborted, locked_out = run_tier4_foreground_assist(
                        self.server.cua,
                        self.wid,
                        self.focus_guard,
                        lambda: sendinput_scroll(self.root_x + cx, self.root_y + cy, w_dy, w_dx),
                        coordinator=self.coord,
                        target_pid=self.pid,
                    )
                    tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_scroll")
        elif explicit_fg and self.allow_activate:
            used_fg = True
            w_dy = lines_to_wheel_delta(dy)
            w_dx = -lines_to_wheel_delta(dx)
            hold_after = should_hold_foreground_after_step(self.actions, step_idx, self.allow_activate)
            ok, aborted, locked_out = self.run_in_batch_fg(
                hold_after,
                lambda: sendinput_scroll(self.root_x + cx, self.root_y + cy, w_dy, w_dx),
            )
            tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_scroll")

        if not used_fg:
            self.focus_guard.restore_if_stolen(prev_fg, start_pos, self.wid, self.pid, self.server.cua)
        if ok:
            self.cache_dirty = True
            self.ax_fresh = False
        return self.record({"type": "scroll", "delta": dy, "dx": dx, "ok": ok, "tier": tier}, step_idx)

    def _handle_drag_or_stroke(self, step: dict[str, Any], step_idx: int, kind: str, is_optional: bool = False) -> bool:
        points_rel: list[tuple[int, int]] = []
        used_selector_endpoints = False
        raw_points = step.get("points")
        if isinstance(raw_points, list):
            for item in raw_points:
                if isinstance(item, (list, tuple)) and len(item) >= 2:
                    points_rel.append((int(round(float(item[0]) * self.inv_sx)), int(round(float(item[1]) * self.inv_sy))))
                elif isinstance(item, dict) and item.get("x") is not None and item.get("y") is not None:
                    points_rel.append((int(round(float(item["x"]) * self.inv_sx)), int(round(float(item["y"]) * self.inv_sy))))
            if bool(step.get("closed", False)) and len(points_rel) >= 2 and points_rel[-1] != points_rel[0]:
                points_rel.append(points_rel[0])
            if len(points_rel) < 2:
                return self.record({"type": kind, "ok": False, "tier": "invalid_points"}, step_idx)
        elif kind in {"stroke", "path"}:
            return self.record({"type": kind, "ok": False, "tier": "invalid_points"}, step_idx)
        else:
            start_pt, start_missing, start_sel = _resolve_drag_endpoint(self.server, self.wid, step, "from_", self.inv_sx, self.inv_sy)
            end_pt, end_missing, end_sel = _resolve_drag_endpoint(self.server, self.wid, step, "to_", self.inv_sx, self.inv_sy)
            if start_missing or end_missing or start_pt is None or end_pt is None:
                if is_optional:
                    return self.record({"type": kind, "ok": True, "tier": "optional_not_found"}, step_idx)
                return self.record({"type": kind, "ok": False, "tier": "target_not_found"}, step_idx)
            used_selector_endpoints = start_sel or end_sel
            points_rel = [start_pt, end_pt]

        start_pt = points_rel[0]
        end_pt = points_rel[-1]
        points_abs = [(self.root_x + px, self.root_y + py) for px, py in points_rel]
        button = str(step.get("button") or "left").lower()
        default_steps = 6 if len(points_rel) > 2 else 10
        steps_n = int(step.get("steps_per_segment") or step.get("steps") or default_steps)
        curve_mode = str(step.get("curve") or "").strip().lower()
        use_linear = (curve_mode == "linear") or (curve_mode != "ease" and (len(points_rel) > 2 or kind != "drag"))
        modifiers = parse_modifiers(step)
        explicit_fg = bool(step.get("foreground", False))
        is_visual_canvas = len(self.server.cache.get_entries(self.wid)) < 3
        is_canvas_stroke = is_visual_canvas or (kind != "drag") or (not used_selector_endpoints)
        ok = False
        tier = "tier3_win32_drag"
        prev_fg, start_pos = self.focus_guard.capture_before(self.wid, self.server.cua, target_pid=self.pid)
        used_fg = False

        if explicit_fg and self.allow_activate:
            self.notify_overlay(start_pt[0], start_pt[1], click=True)
            used_fg = True
            hold_after = should_hold_foreground_after_step(self.actions, step_idx, self.allow_activate)
            ok, aborted, locked_out = self.run_in_batch_fg(
                hold_after,
                lambda: sendinput_path(points_abs, button, steps_n, modifiers, linear=use_linear),
            )
            tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_drag")
            self.notify_overlay(end_pt[0], end_pt[1], click=False)
        elif _same_pid_other_window_yield(self.server.cua, self.wid, self.pid, self.focus_guard):
            ok = False
            tier = "yielded_user_active"
        else:
            self.notify_overlay(start_pt[0], start_pt[1], click=True)
            before_sig = quick_visual_digest(self.server.cua, self.wid) if (self.allow_activate and is_canvas_stroke) else None
            try:
                win32_background_path(self.server.cua, self.wid, points_rel, button, steps_n, modifiers, linear=use_linear)
                ok = True
            except Exception:
                ok = False
            if self.allow_activate and is_canvas_stroke and (not ok or before_sig is not None):
                need_escalate = not ok
                if ok and before_sig is not None:
                    time.sleep(0.08)
                    after_sig = quick_visual_digest(self.server.cua, self.wid)
                    need_escalate = after_sig is not None and after_sig == before_sig
                if need_escalate:
                    if is_user_hid_active(self.server.cua):
                        ok = False
                        tier = "aborted_user_active"
                    elif is_live_win32():
                        used_fg = True
                        self.release_pid_lock()
                        ok, aborted, locked_out = run_tier4_foreground_assist(
                            self.server.cua,
                            self.wid,
                            self.focus_guard,
                            lambda: sendinput_path(points_abs, button, steps_n, modifiers, linear=use_linear),
                            coordinator=self.coord,
                            target_pid=self.pid,
                        )
                        tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_canvas_drag")
            self.notify_overlay(end_pt[0], end_pt[1], click=False)

        if not used_fg and tier != "yielded_user_active":
            self.focus_guard.restore_if_stolen(prev_fg, start_pos, self.wid, self.pid, self.server.cua)
        if ok:
            self.cache_dirty = True
            self.ax_fresh = False
        drag_log: dict[str, Any] = {"type": kind, "ok": ok, "tier": tier}
        if ok and (kind != "drag" or not used_selector_endpoints):
            drag_log["canvas_draw"] = True
        return self.record(drag_log, step_idx)

    def _handle_capture(self, step: dict[str, Any], step_idx: int) -> bool:
        crop_raw = step.get("crop")
        crop_rect = [int(v) for v in crop_raw] if isinstance(crop_raw, list) and len(crop_raw) == 4 else None
        avoid_black = bool(step.get("avoid_black", True))
        label = str(step.get("label") or "").strip() or f"Frame {len(self.captures) + 1}"
        save_path = step.get("save_path")
        clean_save = save_path.strip() if isinstance(save_path, str) and save_path.strip() else None
        if clean_save:
            try:
                validate_safe_image_output_path(clean_save)
            except ValueError:
                return self.record({"type": "capture", "ok": False, "tier": "invalid_save_path"}, step_idx)
        try:
            cap_img = capture_prepared_pil(
                self.server.cua, self.wid, self.max_edge, crop=crop_rect, target_coord_size=self.cs_size
            )
            src_kind = "printwindow"
            if avoid_black and mean_image_luma(cap_img) < 14.0:
                time.sleep(0.35)
                cap_img = capture_prepared_pil(
                    self.server.cua, self.wid, self.max_edge, crop=crop_rect, target_coord_size=self.cs_size
                )
                src_kind = "printwindow_retry"
            if clean_save:
                save_image_atomic(cap_img, clean_save, quality=85)
            self.captures.append((cap_img, label))
            return self.record({"type": "capture", "ok": True, "tier": src_kind}, step_idx)
        except Exception:
            return self.record({"type": "capture", "ok": False, "tier": "capture_failed"}, step_idx)

    def _handle_annotate(
        self,
        step: dict[str, Any],
        step_idx: int,
        matched: dict[str, Any] | None,
        rx: int | None,
        ry: int | None,
    ) -> bool:
        raw_label = str(step.get("label") or step.get("text") or step.get("value") or "").strip()
        effective_label = raw_label or (str(matched.get("label") or "").strip() if matched is not None else "")
        has_point = rx is not None and ry is not None
        if not effective_label and not has_point:
            return self.record({"type": "annotate", "ok": False, "tier": "missing_label"}, step_idx)
        px = int(rx) if rx is not None else (self.win_w // 2)
        py = int(ry) if ry is not None else min(110, max(24, self.win_h // 5))
        duration_ms = max(300, min(10_000, int(step.get("ms") if step.get("ms") is not None else 2500)))
        target_rect: tuple[int, int, int, int] | None = None
        if matched is not None and isinstance(matched.get("bounds"), (list, tuple)) and len(matched["bounds"]) == 4:
            mb = matched["bounds"]
            target_rect = (
                self.root_x + int(mb[0]),
                self.root_y + int(mb[1]),
                max(8, int(mb[2])),
                max(8, int(mb[3])),
            )
        if self.overlay is not None and hasattr(self.overlay, "show_annotation"):
            try:
                self.overlay.show_annotation(
                    self.root_x + px,
                    self.root_y + py,
                    label=effective_label,
                    target_rect=target_rect,
                    duration_ms=duration_ms,
                    window_id=self.wid,
                    bounds=self.bounds,
                )
            except TypeError:
                pass
        cx_out = int(round(px / self.inv_sx)) if self.inv_sx > 0 else px
        cy_out = int(round(py / self.inv_sy)) if self.inv_sy > 0 else py
        detail = (
            f'"{effective_label[:36]}" @{cx_out},{cy_out} {duration_ms}ms'
            if effective_label
            else f"@{cx_out},{cy_out} {duration_ms}ms"
        )
        return self.record({"type": "annotate", "ok": True, "tier": "overlay_annotate", "detail": detail}, step_idx)


def _execute_batch_impl(
    server: Any,
    win_info: dict[str, Any],
    actions: list[dict[str, Any]],
    allow_activate: bool,
    max_edge: int,
    stop_on_error: bool,
    pid_lock_ref: list[Any],
    fg_release_ref: list[Any] | None = None,
) -> tuple[list[dict[str, Any]], list[tuple[Image.Image, str]], bool]:
    session = _WinBatchSession(
        server=server,
        win_info=win_info,
        actions=actions,
        allow_activate=allow_activate,
        max_edge=max_edge,
        stop_on_error=stop_on_error,
        pid_lock_ref=pid_lock_ref,
        fg_release_ref=fg_release_ref,
    )
    return session.run()
