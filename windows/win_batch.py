#!/usr/bin/env python3
"""Batched action execution engine for the Windows CUA MCP server."""

from __future__ import annotations

import time
from pathlib import Path
from typing import Any

from PIL import Image

from win_capture import capture_prepared_pil, mean_image_luma, quick_visual_digest
from win_input import (
    FocusStealPreventer,
    _split_ellipsis_title,
    lines_to_wheel_delta,
    normalize_window_title_for_tab_match,
    normalize_window_title_full,
    parse_modifiers,
    text_value_matches,
    titles_match_for_tab_guard,
    win32_background_click,
    win32_background_drag,
    win32_background_hover,
    win32_background_path,
    win32_background_scroll,
    win32_background_type,
)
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
    non_mutating = {"wait_ms", "wait_text", "wait_gone", "wait_change", "capture"}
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
            eid=matched["id"],
            runtime_id=matched.get("runtime_id"),
            kind=kind,
            value=value,
            action=action,
            root_origin=root_origin,
            is_tab=bool(matched.get("is_tab")),
        )
    ok, tier = uia.act(
        wid,
        eid=matched["id"],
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
                wid, eid=matched["id"], runtime_id=matched.get("runtime_id"), kind="read_state", root_origin=root_origin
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
    non_mutating_kinds = {"wait_ms", "wait_text", "wait_gone", "wait_change", "capture"}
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
    try:
        return _execute_batch_impl(
            server,
            win_info,
            actions,
            allow_activate=allow_activate,
            max_edge=max_edge,
            stop_on_error=stop_on_error,
            pid_lock_ref=pid_lock_ref,
        )
    finally:
        if pid_lock_ref[0] is not None:
            pid_lock_ref[0].unlock()
            pid_lock_ref[0] = None


def _execute_batch_impl(
    server: Any,
    win_info: dict[str, Any],
    actions: list[dict[str, Any]],
    allow_activate: bool,
    max_edge: int,
    stop_on_error: bool,
    pid_lock_ref: list[Any],
) -> tuple[list[dict[str, Any]], list[tuple[Image.Image, str]], bool]:
    wid = int(win_info["window_id"])
    pid = int(win_info.get("pid") or 0)
    bounds = win_info.get("bounds") or [0, 0, 1280, 720]
    root_x, root_y, win_w, win_h = [int(v) for v in bounds]
    root_origin = (root_x, root_y)
    coord = getattr(server, "coord", None)
    non_mutating_kinds = {"wait_ms", "wait_text", "wait_gone", "wait_change", "capture"}

    def _ensure_pid_lock() -> bool:
        if coord is None or pid_lock_ref[0] is not None:
            return True
        handle = coord.acquire_pid_lock(pid, timeout_s=15.0)
        if handle is None:
            return False
        pid_lock_ref[0] = handle
        return True

    def _release_pid_lock() -> None:
        if pid_lock_ref[0] is not None:
            pid_lock_ref[0].unlock()
            pid_lock_ref[0] = None

    prev_entries = server.cache.get_entries(wid)
    prev_tabs = server.cache.get_all_tabs(wid) if hasattr(server.cache, "get_all_tabs") else []
    prev_title = server.cache.get_last_title(wid)
    blocked_kind = _detect_user_switched_tab(win_info, prev_entries, prev_tabs, prev_title, actions)
    if blocked_kind is not None:
        guard_logs: list[dict[str, Any]] = [{"type": blocked_kind, "ok": False, "tier": "user_switched_tab"}]
        if stop_on_error and len(actions) > 1:
            for rem in actions[1:]:
                if isinstance(rem, dict) and isinstance(rem.get("click"), str):
                    rk = "click"
                elif isinstance(rem, dict):
                    rk = str(rem.get("type") or "?").strip().lower() or "?"
                else:
                    rk = "?"
                guard_logs.append({"type": rk, "ok": False, "tier": "skipped_after_failure"})
        return (guard_logs, [], False)

    cs_size = server.cache.get_coord_space(wid) or (win_w, win_h)
    cs_w, cs_h = cs_size
    inv_sx = (float(win_w) / float(cs_w)) if cs_w > 0 else 1.0
    inv_sy = (float(win_h) / float(cs_h)) if cs_h > 0 else 1.0

    # Only walk pre-batch when cache is empty (never renumber observed e1..eN IDs after >3s LLM latency)
    if not prev_entries:
        server._walk_and_cache(win_info)

    logs: list[dict[str, Any]] = []
    captures: list[tuple[Image.Image, str]] = []
    cache_dirty = False
    ax_fresh = False
    focus_guard: FocusStealPreventer = server.focus_guard
    overlay = getattr(server, "overlay", None)

    def _notify_overlay(rx_val: int | None, ry_val: int | None, click: bool) -> None:
        if overlay is not None and rx_val is not None and ry_val is not None:
            try:
                overlay.move_and_pulse(root_x + int(rx_val), root_y + int(ry_val), click=click, window_id=wid, bounds=bounds)
            except TypeError:
                overlay.move_and_pulse(root_x + int(rx_val), root_y + int(ry_val), click=click)

    def _refresh_live_bounds(m: dict[str, Any] | None, cur_rx: int | None, cur_ry: int | None) -> tuple[int | None, int | None]:
        if m is None or not is_live_win32() or not hasattr(server.uia, "act_detailed") or not server.uia.is_supported():
            return (cur_rx, cur_ry)
        st = server.uia.act_detailed(
            wid, eid=m["id"], runtime_id=m.get("runtime_id"), kind="read_state", root_origin=root_origin
        )
        if st.get("ok"):
            return _update_center_from_bounds(st.get("bounds"), cur_rx, cur_ry)
        return (cur_rx, cur_ry)

    def _record(entry: dict[str, Any], step_idx: int) -> bool:
        logs.append(entry)
        if not bool(entry.get("ok")) and stop_on_error:
            for rem in actions[step_idx + 1 :]:
                if isinstance(rem, dict) and isinstance(rem.get("click"), str):
                    rem_kind = "click"
                elif isinstance(rem, dict):
                    rem_kind = str(rem.get("type") or "?").strip().lower() or "?"
                else:
                    rem_kind = "?"
                logs.append({"type": rem_kind, "ok": False, "tier": "skipped_after_failure"})
            return False
        return True

    for step_idx, raw_step in enumerate(actions):
        if not isinstance(raw_step, dict):
            if not _record({"type": "?", "ok": False, "tier": "invalid_step"}, step_idx):
                break
            continue
        step = {"type": "click", "id": raw_step["click"]} if isinstance(raw_step.get("click"), str) else dict(raw_step)
        kind = str(step.get("type") or "").strip().lower()
        next_raw = actions[step_idx + 1] if (step_idx + 1 < len(actions) and isinstance(actions[step_idx + 1], dict)) else {}
        next_kind = "click" if isinstance(next_raw.get("click"), str) else str(next_raw.get("type") or "").strip().lower()
        eid = step.get("id") or step.get("element")
        query = step.get("query")
        role = step.get("role")
        nth = int(step.get("nth") or 0)

        if kind == "wait_ms":
            ax_fresh = False
            ms = max(10, min(5000, int(step.get("ms") or 200)))
            if ms > 250:
                _release_pid_lock()
            time.sleep(ms / 1000.0)
            if not _record({"type": "wait_ms", "ms": ms, "ok": True, "tier": "timer"}, step_idx):
                break
            continue

        if kind in {"wait_text", "wait_gone"}:
            _release_pid_lock()
            target_q = str(query or step.get("text") or step.get("value") or "").strip()
            if not target_q:
                if not _record({"type": kind, "query": "", "ok": False, "tier": "missing_query"}, step_idx):
                    break
                continue
            raw_t = step.get("timeout_ms") if step.get("timeout_ms") is not None else step.get("ms")
            timeout_ms = max(100, min(8000, int(raw_t if raw_t is not None else 2500)))
            deadline = time.monotonic() + (timeout_ms / 1000.0)
            satisfied = False
            poll_iter = 0
            while True:
                server._walk_and_cache(win_info, preserve_ids=True)
                exists = server.cache.lookup(wid, query=target_q, role=role) is not None
                if (kind == "wait_text" and exists) or (kind == "wait_gone" and not exists):
                    satisfied = True
                    break
                if time.monotonic() >= deadline:
                    break
                poll_iter += 1
                time.sleep(0.08 if poll_iter <= 3 else (0.14 if poll_iter <= 8 else 0.22))
            cache_dirty = False
            ax_fresh = True
            if not _record({"type": kind, "query": target_q, "ok": satisfied, "tier": "uia_poll"}, step_idx):
                break
            continue

        if kind == "wait_change":
            _release_pid_lock()
            raw_t = step.get("timeout_ms") if step.get("timeout_ms") is not None else step.get("ms")
            timeout_ms = max(100, min(8000, int(raw_t if raw_t is not None else 2500)))
            base_sig = [(e.get("id"), e.get("role"), e.get("label"), e.get("value"), e.get("selected")) for e in server.cache.get_entries(wid)]
            deadline = time.monotonic() + (timeout_ms / 1000.0)
            changed = False
            poll_iter = 0
            while True:
                cur_entries = server._walk_and_cache(win_info, preserve_ids=True)
                cur_sig = [(e.get("id"), e.get("role"), e.get("label"), e.get("value"), e.get("selected")) for e in cur_entries]
                if cur_sig != base_sig:
                    changed = True
                    break
                if time.monotonic() >= deadline:
                    break
                poll_iter += 1
                time.sleep(0.08 if poll_iter <= 3 else (0.14 if poll_iter <= 8 else 0.22))
            cache_dirty = False
            ax_fresh = True
            if not _record({"type": "wait_change", "ok": changed, "tier": "uia_poll"}, step_idx):
                break
            continue

        step_explicit_fg = bool(step.get("foreground", False)) and allow_activate
        if kind not in non_mutating_kinds and kind != "select_file" and not step_explicit_fg:
            if kind == "key":
                key_spec_pre = str(step.get("value") or step.get("key") or "")
                key_ok_pre, key_err_pre = _validate_windows_key_spec(server.cua, key_spec_pre)
                if not key_ok_pre:
                    entry = {"type": "key", "key": key_spec_pre, "ok": False, "tier": "unknown_key"}
                    if key_err_pre:
                        entry["detail"] = key_err_pre
                    if not _record(entry, step_idx):
                        break
                    continue
            if not _ensure_pid_lock():
                if not _record({"type": kind or "?", "ok": False, "tier": "pid_lock_timeout"}, step_idx):
                    break
                continue

        if kind == "key":
            key_spec = str(step.get("value") or step.get("key") or "")
            explicit_fg = bool(step.get("foreground", False))
            hold_ms = max(0, min(3000, int(step.get("hold_ms") or 0)))
            key_ok, key_err_detail = _validate_windows_key_spec(server.cua, key_spec)
            if not key_ok:
                entry = {"type": "key", "key": key_spec, "ok": False, "tier": "unknown_key"}
                if key_err_detail:
                    entry["detail"] = key_err_detail
                if not _record(entry, step_idx):
                    break
                continue
            ok = False
            tier = "tier3_win32_key"
            if explicit_fg and allow_activate:
                _release_pid_lock()

                def _fg_key() -> bool:
                    try:
                        return sendinput_key_chord(server.cua, key_spec, hold_ms=hold_ms)
                    except Exception:
                        return False

                ok, aborted, locked_out = run_tier4_foreground_assist(
                    server.cua, wid, focus_guard, _fg_key, coordinator=coord, target_pid=pid
                )
                tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground")
            elif _same_pid_other_window_yield(server.cua, wid, pid, focus_guard):
                ok = False
                tier = "yielded_user_active"
            else:
                prev_fg, start_pos = focus_guard.capture_before(wid, server.cua, target_pid=pid)
                try:
                    k_payload: dict[str, Any] = {"type": "key", "key": key_spec}
                    if hold_ms > 0:
                        k_payload["hold_ms"] = hold_ms
                    server.cua.dispatch_window_action(wid, k_payload)
                    ok = True
                except ValueError:
                    ok = False
                    tier = "unknown_key"
                except Exception:
                    ok = False
                focus_guard.restore_if_stolen(prev_fg, start_pos, wid, pid, server.cua)
            if ok:
                cache_dirty = True
                ax_fresh = False
                if "+" in key_spec and next_kind and next_kind != "wait_ms":
                    time.sleep(0.10)
            if not _record({"type": "key", "key": key_spec, "ok": ok, "tier": tier}, step_idx):
                break
            continue

        if cache_dirty and (query is not None or (eid is not None and server.cache.lookup(wid, eid=str(eid)) is None)):
            server._walk_and_cache(win_info, preserve_ids=True)
            cache_dirty = False

        matched = server.cache.lookup(
            wid,
            eid=str(eid) if eid is not None else None,
            query=str(query) if query is not None else None,
            role=str(role) if role is not None else None,
            nth=nth,
        )
        rx = int(round(float(step["x"]) * inv_sx)) if step.get("x") is not None else None
        ry = int(round(float(step["y"]) * inv_sy)) if step.get("y") is not None else None
        if (rx is None or ry is None) and matched is not None:
            rx, ry = matched["center"]
            if cache_dirty:
                rx, ry = _refresh_live_bounds(matched, rx, ry)

        has_explicit_coords = step.get("x") is not None and step.get("y") is not None
        has_selector = (eid is not None and str(eid).strip() != "") or (query is not None and str(query).strip() != "")
        if kind in {"click", "ax_action", "type", "set_value", "hover", "move", "select", "select_file"} and (
            (has_selector and matched is None and not has_explicit_coords)
            or (kind in {"click", "ax_action", "select"} and matched is None and not has_explicit_coords)
        ):
            if not _record({"type": kind, "ok": False, "tier": "target_not_found"}, step_idx):
                break
            continue

        if kind == "select_file":
            ax_fresh = False
            raw_path = str(step.get("path") or step.get("value") or "").strip()
            if not raw_path:
                if not _record({"type": "select_file", "ok": False, "tier": "missing_path"}, step_idx):
                    break
                continue
            try:
                resolved = Path(raw_path).expanduser().resolve(strict=True)
            except OSError:
                resolved = None
            if resolved is None or not resolved.is_file():
                if not _record({"type": "select_file", "path": raw_path, "ok": False, "tier": "file_not_found"}, step_idx):
                    break
                continue
            _release_pid_lock()
            sf_hid_lock = coord.acquire_hid_lock(timeout_s=15.0) if coord is not None else None
            if coord is not None and sf_hid_lock is None:
                if not _record({"type": "select_file", "path": str(resolved), "ok": False, "tier": "hid_lock_timeout"}, step_idx):
                    break
                continue
            sf_pid_lock = coord.acquire_pid_lock(pid, timeout_s=15.0) if coord is not None else None
            if coord is not None and sf_pid_lock is None:
                if sf_hid_lock is not None:
                    sf_hid_lock.unlock()
                if not _record({"type": "select_file", "path": str(resolved), "ok": False, "tier": "pid_lock_timeout"}, step_idx):
                    break
                continue
            sf_err_detail: str | None = None
            try:
                if _same_pid_other_window_yield(server.cua, wid, pid, focus_guard):
                    sf_ok, sf_tier = False, "yielded_user_active"
                else:
                    prev_fg, start_pos = focus_guard.capture_before(wid, server.cua, target_pid=pid)
                    if matched is not None or (rx is not None and ry is not None):
                        _notify_overlay(rx, ry, click=True)
                        trig_ok = False
                        if matched is not None and server.uia.is_supported():
                            trig_ok, _ = server.uia.act(wid, eid=matched["id"], runtime_id=matched.get("runtime_id"), kind="click")
                        if not trig_ok and rx is not None and ry is not None:
                            try:
                                server.cua.dispatch_window_action(wid, {"type": "click", "x": int(rx), "y": int(ry), "button": "left", "double": False})
                                trig_ok = True
                            except Exception:
                                trig_ok = False
                        if trig_ok:
                            time.sleep(0.45)
                    try:
                        sf_res = server.cua.select_file_in_dialog(wid, str(resolved))
                        if isinstance(sf_res, dict) and sf_res.get("dialog_closed") is False:
                            sf_ok, sf_tier = False, "select_file_dialog_still_open"
                        else:
                            sf_ok, sf_tier = True, "tier1_select_file"
                            cache_dirty = True
                    except Exception as exc:
                        sf_ok, sf_tier = False, "select_file_failed"
                        sf_err_detail = str(exc)[:120]
                    finally:
                        focus_guard.restore_if_stolen(prev_fg, start_pos, wid, pid, server.cua)
            finally:
                if sf_pid_lock is not None:
                    sf_pid_lock.unlock()
                if sf_hid_lock is not None:
                    sf_hid_lock.unlock()
            sf_entry: dict[str, Any] = {"type": "select_file", "path": str(resolved), "ok": sf_ok, "tier": sf_tier}
            if sf_err_detail:
                sf_entry["detail"] = sf_err_detail
            if not _record(sf_entry, step_idx):
                break
            continue

        if kind == "select":
            option_q = str(step.get("option") or step.get("value") or step.get("text") or "").strip()
            if not option_q:
                if not _record({"type": "select", "ok": False, "tier": "missing_option"}, step_idx):
                    break
                continue
            if matched is not None and str(matched.get("value") or "").strip().lower() == option_q.lower():
                if not _record({"type": "select", "option": option_q, "ok": True, "tier": "already_selected"}, step_idx):
                    break
                continue

            if _same_pid_other_window_yield(server.cua, wid, pid, focus_guard):
                if not _record({"type": "select", "option": option_q, "ok": False, "tier": "yielded_user_active"}, step_idx):
                    break
                continue

            prev_fg, start_pos = focus_guard.capture_before(wid, server.cua, target_pid=pid)
            _notify_overlay(rx, ry, click=True)
            opened = False
            if matched is not None and server.uia.is_supported():
                u_open = _uia_act_compat(server.uia, wid, matched, kind="click", action="AXPress", root_origin=root_origin)
                rx, ry = _update_center_from_bounds(u_open.get("bounds"), rx, ry)
                opened = bool(u_open.get("ok"))
            if not opened and rx is not None and ry is not None:
                try:
                    win32_background_click(server.cua, wid, int(rx), int(ry), "left", False, [])
                    opened = True
                except Exception:
                    opened = False
            if not opened:
                focus_guard.restore_if_stolen(prev_fg, start_pos, wid, pid, server.cua)
                if not _record({"type": "select", "option": option_q, "ok": False, "tier": "select_open_failed"}, step_idx):
                    break
                continue

            raw_t = step.get("timeout_ms") if step.get("timeout_ms") is not None else step.get("ms")
            timeout_ms = max(100, min(8000, int(raw_t if raw_t is not None else 2000)))
            deadline = time.monotonic() + (timeout_ms / 1000.0)
            trig_rid = str(matched.get("runtime_id") or "") if matched is not None else ""
            trig_bounds = matched.get("bounds") if matched is not None else None
            trig_role = str(matched.get("norm_role") or "") if matched is not None else ""
            opt_match: dict[str, Any] | None = None
            opt_needle = option_q.lower()
            while True:
                cur_entries = server._walk_and_cache(win_info, preserve_ids=True)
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
                    server.cua.dispatch_window_action(wid, {"type": "key", "key": "escape"})
                except Exception:
                    pass
                focus_guard.restore_if_stolen(prev_fg, start_pos, wid, pid, server.cua)
                cache_dirty = True
                ax_fresh = False
                if not _record({"type": "select", "option": option_q, "ok": False, "tier": "option_not_found"}, step_idx):
                    break
                continue

            ox, oy = opt_match["center"]
            _notify_overlay(ox, oy, click=True)
            picked = False
            pick_tier = "tier1_uia_select"
            if server.uia.is_supported():
                u_pick = _uia_act_compat(server.uia, wid, opt_match, kind="click", action="AXPress", root_origin=root_origin)
                picked = bool(u_pick.get("ok"))
            if not picked:
                try:
                    win32_background_click(server.cua, wid, int(ox), int(oy), "left", False, [])
                    picked = True
                    pick_tier = "tier3_win32_select"
                except Exception:
                    picked = False
            focus_guard.restore_if_stolen(prev_fg, start_pos, wid, pid, server.cua)
            if picked:
                cache_dirty = True
                ax_fresh = False
            if not _record({"type": "select", "option": option_q, "ok": picked, "tier": pick_tier}, step_idx):
                break
            continue

        if kind in {"hover", "move"}:
            ax_fresh = False
            hx = int(rx if rx is not None else (win_w // 2))
            hy = int(ry if ry is not None else (win_h // 2))
            explicit_fg = bool(step.get("foreground", False))
            _notify_overlay(hx, hy, click=False)
            ok = False
            tier = "tier3_win32_hover"
            if explicit_fg and allow_activate:
                _release_pid_lock()
                ok, aborted, locked_out = run_tier4_foreground_assist(
                    server.cua,
                    wid,
                    focus_guard,
                    lambda: (
                        getattr(server.cua, "set_cursor_pos", lambda _p: None)((root_x + hx, root_y + hy)) is None
                        and win32_background_hover(server.cua, wid, hx, hy)
                    ),
                    coordinator=coord,
                    target_pid=pid,
                )
                tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_hover")
            else:
                try:
                    ok = win32_background_hover(server.cua, wid, hx, hy)
                except Exception:
                    ok = False
            if not _record({"type": kind, "ok": ok, "tier": tier}, step_idx):
                break
            continue

        if kind in {"click", "ax_action"}:
            button = str(step.get("button") or "left").lower()
            double = bool(step.get("double", False))
            explicit_fg = bool(step.get("foreground", False))
            modifiers = parse_modifiers(step)
            act_name = str(step.get("action") or "AXPress")
            is_toggle_or_tab = _is_toggle_or_tab(matched)
            is_visual_canvas = len(server.cache.get_entries(wid)) < 3
            is_coord_canvas_click = is_visual_canvas or (matched is None and has_explicit_coords)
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
                and not hasattr(server.uia, "act_detailed")
            ):
                ok = True
                tier = "already_selected"

            before_title = _fresh_title(server, wid, str(win_info.get("title") or "")) if (not ok and is_toggle_or_tab) else str(win_info.get("title") or "")
            prev_fg, start_pos = focus_guard.capture_before(wid, server.cua, target_pid=pid)
            used_fg = False

            if not ok and not explicit_fg and not modifiers and matched is not None and button == "left" and not double:
                if act_name == "AXScrollToVisible" or server.uia.is_supported():
                    u_res = _uia_act_compat(
                        server.uia,
                        wid,
                        matched,
                        kind="ax_action" if kind == "ax_action" else "click",
                        action=act_name,
                        root_origin=root_origin,
                    )
                    rx, ry = _update_center_from_bounds(u_res.get("bounds"), rx, ry)
                    u_ok = bool(u_res.get("ok"))
                    u_tier = str(u_res.get("tier") or "uia")
                    if u_tier == "already_selected" and u_ok:
                        ok = True
                        tier = "already_selected"
                    elif u_ok:
                        _notify_overlay(rx, ry, click=True)
                        if u_res.get("is_toggle_or_tab") and kind == "click":
                            before_sel = bool(u_res.get("before_selected")) if "before_selected" in u_res else bool(matched.get("selected"))
                            if u_res.get("changed") or _verify_toggle_or_tab(
                                server, wid, matched, root_origin, before_sel, before_title, timeout_s=0.12
                            ):
                                ok = True
                                tier = f"{u_tier}_verified"
                        else:
                            ok = True
                            tier = u_tier

            if not ok and not explicit_fg and rx is not None and ry is not None:
                if _same_pid_other_window_yield(server.cua, wid, pid, focus_guard):
                    ok = False
                    tier = "yielded_user_active"
                else:
                    _notify_overlay(rx, ry, click=True)
                    # Take pre/post PrintWindow digest + 80ms visual check on visual canvas/game surfaces or coordinate-only canvas clicks
                    before_sig = quick_visual_digest(server.cua, wid) if (allow_activate and is_coord_canvas_click) else None
                    live_before_sel = bool(matched.get("selected")) if matched is not None else False
                    if is_toggle_or_tab and matched is not None and is_live_win32() and hasattr(server.uia, "act_detailed") and server.uia.is_supported():
                        pre_st = server.uia.act_detailed(
                            wid, eid=matched["id"], runtime_id=matched.get("runtime_id"), kind="read_state", root_origin=root_origin
                        )
                        if pre_st.get("ok"):
                            live_before_sel = bool(pre_st.get("selected"))
                    try:
                        win32_background_click(server.cua, wid, int(rx), int(ry), button, double, modifiers)
                        ok = True
                        tier = "tier3_win32_msg"
                    except Exception:
                        ok = False

                    if ok and is_toggle_or_tab and hasattr(server.uia, "act_detailed") and server.uia.is_supported():
                        if _verify_toggle_or_tab(
                            server, wid, matched, root_origin, live_before_sel, before_title, timeout_s=0.16
                        ):
                            tier = "tier3_win32_verified"
                        else:
                            ok = False
                            tier = "tier3_win32_unverified"

                    if allow_activate and is_coord_canvas_click and (not ok or before_sig is not None):
                        need_escalate = not ok
                        if ok and before_sig is not None and tier != "tier3_win32_verified":
                            time.sleep(0.08)
                            after_sig = quick_visual_digest(server.cua, wid)
                            need_escalate = after_sig is not None and after_sig == before_sig
                        if need_escalate:
                            if is_user_hid_active(server.cua):
                                ok = False
                                tier = "aborted_user_active"
                            elif modifiers and is_live_win32():
                                used_fg = True
                                _release_pid_lock()
                                ok, aborted, locked_out = run_tier4_foreground_assist(
                                    server.cua,
                                    wid,
                                    focus_guard,
                                    lambda: sendinput_click(root_x + int(rx), root_y + int(ry), button, double, modifiers),
                                    coordinator=coord,
                                    target_pid=pid,
                                )
                                tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground")
                            else:
                                cua_step = {"type": "click", "x": int(rx), "y": int(ry), "button": button, "double": double}
                                _release_pid_lock()
                                mh_hid = coord.acquire_hid_lock(timeout_s=15.0) if coord is not None else None
                                mh_pid = None
                                if coord is not None and mh_hid is None:
                                    ok = False
                                    tier = "hid_lock_timeout"
                                else:
                                    try:
                                        if coord is not None:
                                            mh_pid = coord.acquire_pid_lock(pid, timeout_s=15.0)
                                        if coord is not None and mh_pid is None:
                                            ok = False
                                            tier = "pid_lock_timeout"
                                        else:
                                            try:
                                                if server.cua._windows_cursor_micro_hop(wid, cua_step):
                                                    ok = True
                                                    tier = "tier4_micro_hop"
                                            except Exception:
                                                pass
                                    finally:
                                        if mh_pid is not None:
                                            mh_pid.unlock()
                                        if mh_hid is not None:
                                            mh_hid.unlock()

            elif explicit_fg and allow_activate and rx is not None and ry is not None:
                _notify_overlay(rx, ry, click=True)
                used_fg = True
                _release_pid_lock()
                ok, aborted, locked_out = run_tier4_foreground_assist(
                    server.cua,
                    wid,
                    focus_guard,
                    lambda: sendinput_click(root_x + int(rx), root_y + int(ry), button, double, modifiers),
                    coordinator=coord,
                    target_pid=pid,
                )
                tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground")

            if not used_fg and tier not in {"already_selected", "yielded_user_active"}:
                focus_guard.restore_if_stolen(prev_fg, start_pos, wid, pid, server.cua)
            if ok and tier != "already_selected":
                cache_dirty = True
                ax_fresh = False
                if next_kind and next_kind != "wait_ms":
                    time.sleep(0.10)
            if not _record({"type": kind, "ok": ok, "tier": tier}, step_idx):
                break
            continue

        if kind in {"type", "set_value"}:
            text_val = str(step.get("value") if step.get("value") is not None else (step.get("text") or ""))
            submit = bool(step.get("submit", False))
            should_append = bool(step.get("append", False))
            should_clear = bool(step.get("clear", not should_append))
            explicit_fg = bool(step.get("foreground", False))
            shift_enter_newlines = bool(step.get("shift_enter_newlines", False))
            ok = False
            tier = "none"
            step_detail: str | None = None
            prev_fg, start_pos = focus_guard.capture_before(wid, server.cua, target_pid=pid)
            used_fg = False

            if explicit_fg and allow_activate:
                _notify_overlay(rx, ry, click=True)
                used_fg = True
                _release_pid_lock()

                def _fg_type() -> bool:
                    if rx is not None and ry is not None:
                        sendinput_click(root_x + int(rx), root_y + int(ry), "left", False, [])
                        time.sleep(0.04)
                    if should_clear:
                        sendinput_key_chord(server.cua, "ctrl+a")
                        time.sleep(0.025)
                        sendinput_key_chord(server.cua, "backspace")
                        time.sleep(0.025)
                    typed = sendinput_unicode_text(text_val, shift_enter_newlines=shift_enter_newlines)
                    if typed and submit:
                        time.sleep(0.05)
                        sendinput_key_chord(server.cua, "return")
                    return typed

                ok, aborted, locked_out = run_tier4_foreground_assist(
                    server.cua, wid, focus_guard, _fg_type, coordinator=coord, target_pid=pid
                )
                tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_type")

            allow_direct_uia_set = (
                not ok
                and not explicit_fg
                and should_clear
                and not should_append
                and not (shift_enter_newlines and "\n" in text_val)
                and matched is not None
                and ((kind == "set_value") or not bool(matched.get("in_web_content", False)))
                and server.uia.is_supported()
            )
            if allow_direct_uia_set:
                u_res = _uia_act_compat(
                    server.uia, wid, matched, kind="set_value", value=text_val, root_origin=root_origin
                )
                rx, ry = _update_center_from_bounds(u_res.get("bounds"), rx, ry)
                if u_res.get("ok"):
                    rb = u_res.get("readback")
                    if rb is None or u_res.get("is_password") or text_value_matches(str(rb), text_val, appended=False):
                        _notify_overlay(rx, ry, click=True)
                        ok = True
                        tier = str(u_res.get("tier") or "tier1_uia_value")
                        if submit:
                            time.sleep(0.045)
                            try:
                                key_payload: dict[str, Any] = {"type": "key", "key": "return"}
                                if rx is not None and ry is not None:
                                    key_payload["x"] = int(rx)
                                    key_payload["y"] = int(ry)
                                server.cua.dispatch_window_action(wid, key_payload)
                            except Exception:
                                pass

            if not ok and not explicit_fg:
                if _same_pid_other_window_yield(server.cua, wid, pid, focus_guard):
                    ok = False
                    tier = "yielded_user_active"
                else:
                    _notify_overlay(rx, ry, click=True)
                    can_verify_uia = (
                        matched is not None
                        and is_live_win32()
                        and hasattr(server.uia, "act_detailed")
                        and server.uia.is_supported()
                    )
                    before_val = str(matched.get("value") or "") if matched is not None else ""
                    focus_blocked_clear = False
                    already_clicked_focus = False
                    if can_verify_uia and should_clear and rx is not None and ry is not None:
                        # Click to focus field and verify focus before posting Ctrl+A (prevents whole-page selection)
                        try:
                            win32_background_click(server.cua, wid, int(rx), int(ry), "left", False, [])
                            already_clicked_focus = True
                        except Exception:
                            pass
                        time.sleep(0.035)
                        st_pre = server.uia.act_detailed(
                            wid, eid=matched["id"], runtime_id=matched.get("runtime_id"), kind="read_state", root_origin=root_origin
                        )
                        if st_pre.get("ok"):
                            before_val = str(st_pre.get("value") or before_val)
                            if before_val and not st_pre.get("focused"):
                                focus_blocked_clear = True
                                ok = False
                                tier = "tier3_focus_failed"
                                step_detail = "field_not_focused"

                    if not focus_blocked_clear:
                        def _poll_readback(max_polls: int) -> tuple[bool, str]:
                            last_rb = ""
                            for _ in range(max_polls):
                                st = server.uia.act_detailed(
                                    wid,
                                    eid=matched["id"],
                                    runtime_id=matched.get("runtime_id"),
                                    kind="read_state",
                                    root_origin=root_origin,
                                )
                                if st.get("ok"):
                                    last_rb = str(st.get("value") or "")
                                    if (
                                        text_value_matches(last_rb, text_val, appended=should_append)
                                        or (st.get("is_password") and st.get("focused"))
                                    ):
                                        return (True, last_rb)
                                time.sleep(0.025)
                            return (False, last_rb)

                        defer_submit = bool(submit and can_verify_uia)
                        try:
                            win32_background_type(
                                server.cua,
                                wid,
                                rx,
                                ry,
                                text_val,
                                clear=should_clear,
                                submit=(submit and not defer_submit),
                                shift_enter_newlines=shift_enter_newlines,
                                click_focus=(not already_clicked_focus),
                            )
                            ok = True
                            tier = "tier3_win32_text"
                        except Exception:
                            ok = False

                        if ok and can_verify_uia:
                            verified, last_val = _poll_readback(8 if len(text_val) > 200 else 5)
                            is_likely_omnibox = (
                                (not bool(matched.get("in_web_content", False)))
                                or text_val.strip().lower().startswith(("http://", "https://"))
                            )
                            if defer_submit and not verified and is_likely_omnibox and not should_append and text_val.strip():
                                exp_low = text_val.strip().lower()
                                act_low = last_val.strip().lower()
                                if len(act_low) > len(exp_low) and act_low.startswith(exp_low):
                                    # Strip browser highlighted inline-autocomplete suffix before hitting Return
                                    try:
                                        server.cua.dispatch_window_action(wid, {"type": "key", "key": "backspace"})
                                        time.sleep(0.028)
                                        verified, last_val = _poll_readback(4)
                                    except Exception:
                                        pass
                            # One automatic gentler-chunk retry if truncated or missed
                            if not verified and not should_append:
                                rx, ry = _refresh_live_bounds(matched, rx, ry)
                                try:
                                    win32_background_type(
                                        server.cua,
                                        wid,
                                        rx,
                                        ry,
                                        text_val,
                                        clear=True,
                                        submit=False,
                                        chunk_size=8,
                                        inter_chunk_s=0.010,
                                        shift_enter_newlines=shift_enter_newlines,
                                        click_focus=True,
                                    )
                                    verified, last_val = _poll_readback(8 if len(text_val) > 200 else 6)
                                    if defer_submit and not verified and is_likely_omnibox and text_val.strip():
                                        exp_low = text_val.strip().lower()
                                        act_low = last_val.strip().lower()
                                        if len(act_low) > len(exp_low) and act_low.startswith(exp_low):
                                            server.cua.dispatch_window_action(wid, {"type": "key", "key": "backspace"})
                                            time.sleep(0.028)
                                            verified, last_val = _poll_readback(4)
                                except Exception:
                                    pass
                            if defer_submit:
                                time.sleep(0.035)
                                try:
                                    key_payload = {"type": "key", "key": "return"}
                                    if rx is not None and ry is not None:
                                        key_payload["x"] = int(rx)
                                        key_payload["y"] = int(ry)
                                    server.cua.dispatch_window_action(wid, key_payload)
                                except Exception:
                                    pass
                            if verified:
                                tier = "tier3_win32_type_verified"
                            elif not submit:
                                ok = False
                                tier = (
                                    "tier3_type_truncated"
                                    if (last_val.strip() and last_val != before_val)
                                    else "tier3_type_unverified"
                                )
                                step_detail = f"expected_len={len(text_val)} actual_len={len(last_val)}"

            if not used_fg and tier != "yielded_user_active":
                focus_guard.restore_if_stolen(prev_fg, start_pos, wid, pid, server.cua)
            if ok:
                cache_dirty = True
                ax_fresh = False
                if next_kind and next_kind != "wait_ms":
                    time.sleep(0.08)
            log_item: dict[str, Any] = {"type": kind, "ok": ok, "tier": tier}
            if step_detail:
                log_item["detail"] = step_detail
            if not _record(log_item, step_idx):
                break
            continue

        if kind == "scroll":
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
            cx = int(rx if rx is not None else (win_w // 2))
            cy = int(ry if ry is not None else (win_h // 2))
            explicit_fg = bool(step.get("foreground", False))
            _notify_overlay(cx, cy, click=False)
            ok = False
            tier = "tier3_win32_scroll"
            prev_fg, start_pos = focus_guard.capture_before(wid, server.cua, target_pid=pid)
            used_fg = False

            if not explicit_fg and server.uia.is_supported() and hasattr(server.uia, "scroll"):
                s_ok, s_tier = server.uia.scroll(
                    wid, bounds, root_x + cx, root_y + cy, dy, dx, eid=matched["id"] if matched else None
                )
                if s_ok:
                    ok = True
                    tier = s_tier
            if not ok and not explicit_fg:
                try:
                    win32_background_scroll(server.cua, wid, cx, cy, dy, dx)
                    ok = True
                except Exception:
                    ok = False
            elif explicit_fg and allow_activate:
                used_fg = True
                _release_pid_lock()
                w_dy = lines_to_wheel_delta(dy)
                w_dx = -lines_to_wheel_delta(dx)
                ok, aborted, locked_out = run_tier4_foreground_assist(
                    server.cua,
                    wid,
                    focus_guard,
                    lambda: sendinput_scroll(root_x + cx, root_y + cy, w_dy, w_dx),
                    coordinator=coord,
                    target_pid=pid,
                )
                tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_scroll")

            if not used_fg:
                focus_guard.restore_if_stolen(prev_fg, start_pos, wid, pid, server.cua)
            if ok:
                cache_dirty = True
                ax_fresh = False
            if not _record({"type": "scroll", "delta": dy, "dx": dx, "ok": ok, "tier": tier}, step_idx):
                break
            continue

        if kind in {"drag", "stroke", "path"}:
            points_rel: list[tuple[int, int]] = []
            used_selector_endpoints = False
            raw_points = step.get("points")
            if isinstance(raw_points, list):
                for item in raw_points:
                    if isinstance(item, (list, tuple)) and len(item) >= 2:
                        points_rel.append((int(round(float(item[0]) * inv_sx)), int(round(float(item[1]) * inv_sy))))
                    elif isinstance(item, dict) and item.get("x") is not None and item.get("y") is not None:
                        points_rel.append((int(round(float(item["x"]) * inv_sx)), int(round(float(item["y"]) * inv_sy))))
                if bool(step.get("closed", False)) and len(points_rel) >= 2 and points_rel[-1] != points_rel[0]:
                    points_rel.append(points_rel[0])
                if len(points_rel) < 2:
                    if not _record({"type": kind, "ok": False, "tier": "invalid_points"}, step_idx):
                        break
                    continue
            elif kind in {"stroke", "path"}:
                if not _record({"type": kind, "ok": False, "tier": "invalid_points"}, step_idx):
                    break
                continue
            else:
                start_pt, start_missing, start_sel = _resolve_drag_endpoint(server, wid, step, "from_", inv_sx, inv_sy)
                end_pt, end_missing, end_sel = _resolve_drag_endpoint(server, wid, step, "to_", inv_sx, inv_sy)
                if start_missing or end_missing or start_pt is None or end_pt is None:
                    if not _record({"type": kind, "ok": False, "tier": "target_not_found"}, step_idx):
                        break
                    continue
                used_selector_endpoints = start_sel or end_sel
                points_rel = [start_pt, end_pt]

            start_pt = points_rel[0]
            end_pt = points_rel[-1]
            points_abs = [(root_x + px, root_y + py) for px, py in points_rel]
            button = str(step.get("button") or "left").lower()
            default_steps = 6 if len(points_rel) > 2 else 10
            steps_n = int(step.get("steps_per_segment") or step.get("steps") or default_steps)
            modifiers = parse_modifiers(step)
            explicit_fg = bool(step.get("foreground", False))
            is_visual_canvas = len(server.cache.get_entries(wid)) < 3
            is_canvas_stroke = is_visual_canvas or (kind != "drag") or (not used_selector_endpoints)
            ok = False
            tier = "tier3_win32_drag"
            prev_fg, start_pos = focus_guard.capture_before(wid, server.cua, target_pid=pid)
            used_fg = False

            if explicit_fg and allow_activate:
                _notify_overlay(start_pt[0], start_pt[1], click=True)
                used_fg = True
                _release_pid_lock()
                ok, aborted, locked_out = run_tier4_foreground_assist(
                    server.cua,
                    wid,
                    focus_guard,
                    lambda: sendinput_path(points_abs, button, steps_n, modifiers),
                    coordinator=coord,
                    target_pid=pid,
                )
                tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_drag")
                _notify_overlay(end_pt[0], end_pt[1], click=False)
            elif _same_pid_other_window_yield(server.cua, wid, pid, focus_guard):
                ok = False
                tier = "yielded_user_active"
            else:
                _notify_overlay(start_pt[0], start_pt[1], click=True)
                before_sig = quick_visual_digest(server.cua, wid) if (allow_activate and is_canvas_stroke) else None
                try:
                    win32_background_path(server.cua, wid, points_rel, button, steps_n, modifiers)
                    ok = True
                except Exception:
                    ok = False
                if allow_activate and is_canvas_stroke and (not ok or before_sig is not None):
                    need_escalate = not ok
                    if ok and before_sig is not None:
                        time.sleep(0.08)
                        after_sig = quick_visual_digest(server.cua, wid)
                        need_escalate = after_sig is not None and after_sig == before_sig
                    if need_escalate:
                        if is_user_hid_active(server.cua):
                            ok = False
                            tier = "aborted_user_active"
                        elif is_live_win32():
                            used_fg = True
                            _release_pid_lock()
                            ok, aborted, locked_out = run_tier4_foreground_assist(
                                server.cua,
                                wid,
                                focus_guard,
                                lambda: sendinput_path(points_abs, button, steps_n, modifiers),
                                coordinator=coord,
                                target_pid=pid,
                            )
                            tier = "hid_lock_timeout" if locked_out else ("aborted_user_active" if aborted else "tier4_foreground_canvas_drag")
                _notify_overlay(end_pt[0], end_pt[1], click=False)

            if not used_fg and tier != "yielded_user_active":
                focus_guard.restore_if_stolen(prev_fg, start_pos, wid, pid, server.cua)
            if ok:
                cache_dirty = True
                ax_fresh = False
            drag_log: dict[str, Any] = {"type": kind, "ok": ok, "tier": tier}
            if ok and (kind != "drag" or not used_selector_endpoints):
                drag_log["canvas_draw"] = True
            if not _record(drag_log, step_idx):
                break
            continue

        if kind == "capture":
            crop_raw = step.get("crop")
            crop_rect = [int(v) for v in crop_raw] if isinstance(crop_raw, list) and len(crop_raw) == 4 else None
            avoid_black = bool(step.get("avoid_black", True))
            label = str(step.get("label") or "").strip() or f"Frame {len(captures) + 1}"
            save_path = step.get("save_path")
            try:
                cap_img = capture_prepared_pil(server.cua, wid, max_edge, crop=crop_rect, target_coord_size=cs_size)
                src_kind = "printwindow"
                if avoid_black and mean_image_luma(cap_img) < 14.0:
                    time.sleep(0.35)
                    cap_img = capture_prepared_pil(server.cua, wid, max_edge, crop=crop_rect, target_coord_size=cs_size)
                    src_kind = "printwindow_retry"
                if isinstance(save_path, str) and save_path.strip():
                    dest = Path(save_path.strip()).expanduser().resolve()
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    if dest.suffix.lower() == ".png":
                        cap_img.save(dest, format="PNG")
                    else:
                        cap_img.convert("RGB").save(dest, format="JPEG", quality=85, optimize=True)
                captures.append((cap_img, label))
                if not _record({"type": "capture", "ok": True, "tier": src_kind}, step_idx):
                    break
            except Exception:
                if not _record({"type": "capture", "ok": False, "tier": "capture_failed"}, step_idx):
                    break
            continue

        if not _record({"type": kind or "?", "ok": False, "error": "unsupported action", "tier": "unsupported"}, step_idx):
            break

    return (logs, captures, ax_fresh)
