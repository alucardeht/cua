#!/usr/bin/env python3
"""Tier 3 Win32 background input, modifiers, focus-steal preventer, and default browser resolution."""

from __future__ import annotations

import ctypes
import ctypes.wintypes
import math
import re
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any, Callable

from win_sendinput import MOD_VK, VK_RETURN, VK_TAB, build_stroke_samples, is_live_win32


WM_KEYDOWN = 0x0100
WM_KEYUP = 0x0101
WM_CHAR = 0x0102
WM_MOUSEMOVE = 0x0200
WM_LBUTTONDOWN = 0x0201
WM_LBUTTONUP = 0x0202
WM_LBUTTONDBLCLK = 0x0203
WM_RBUTTONDOWN = 0x0204
WM_RBUTTONUP = 0x0205
WM_MBUTTONDOWN = 0x0207
WM_MBUTTONUP = 0x0208
WM_MOUSEHWHEEL = 0x020E

MK_LBUTTON = 0x0001
MK_RBUTTON = 0x0002
MK_SHIFT = 0x0004
MK_CONTROL = 0x0008
MK_MBUTTON = 0x0010
VK_BACK = 0x08

_MODIFIER_MAP = {
    "ctrl": "ctrl",
    "control": "ctrl",
    "shift": "shift",
    "alt": "alt",
    "option": "alt",
    "win": "win",
    "cmd": "win",
    "command": "win",
    "meta": "win",
    "super": "win",
}
_MOD_MK = {"ctrl": MK_CONTROL, "shift": MK_SHIFT}


def parse_modifiers(step: dict[str, Any]) -> list[str]:
    raw = step.get("modifiers")
    tokens: list[str] = []
    if isinstance(raw, list):
        tokens = [str(item) for item in raw]
    elif isinstance(raw, str) and raw.strip():
        tokens = [part.strip() for part in raw.split(",") if part.strip()]
    out: list[str] = []
    for tok in tokens:
        mapped = _MODIFIER_MAP.get(tok.strip().lower())
        if mapped and mapped not in out:
            out.append(mapped)
    return out


def normalize_field_text(raw: str) -> str:
    s = (
        (raw or "")
        .replace("\u00a0", " ")
        .replace("\u2007", " ")
        .replace("\u202f", " ")
        .replace("\r\n", "\n")
        .replace("\r", "\n")
        .strip()
        .lower()
    )
    for prefix in ("https://", "http://"):
        if s.startswith(prefix):
            s = s[len(prefix) :]
            break
    if s.startswith("www."):
        s = s[4:]
    while s.endswith("/") and len(s) > 1:
        s = s[:-1]
    return s


def _collapse_line_spaces(raw: str) -> str:
    return "\n".join(" ".join(line.split()) for line in raw.split("\n"))


def text_value_matches(readback: str, expected: str, appended: bool = False) -> bool:
    if expected == "":
        return True if appended else (readback or "").strip() == ""
    norm_rb = normalize_field_text(readback)
    norm_exp = normalize_field_text(expected)
    if not norm_exp:
        return True
    if readback == expected or norm_rb == norm_exp:
        return True
    if appended:
        return (expected in (readback or "")) or (norm_exp in norm_rb)
    flat_rb = _collapse_line_spaces(norm_rb)
    flat_exp = _collapse_line_spaces(norm_exp)
    return flat_rb == flat_exp


def describe_text_mismatch(readback: str, expected: str, is_secret: bool = False) -> str:
    rb = readback or ""
    exp = expected or ""
    base = f"expected_len={len(exp)} actual_len={len(rb)}"
    if is_secret:
        return base
    flat_exp = _collapse_line_spaces(normalize_field_text(exp))
    flat_rb = _collapse_line_spaces(normalize_field_text(rb))
    min_len = min(len(flat_exp), len(flat_rb))
    diff_at = min_len
    for idx in range(min_len):
        if flat_exp[idx] != flat_rb[idx]:
            diff_at = idx
            break

    def _snip(text: str, pos: int) -> str:
        lo = max(0, pos - 12)
        hi = min(len(text), pos + 16)
        return text[lo:hi].replace("\n", "\\n").replace('"', "'")

    return f'{base} diff_at={diff_at} exp="{_snip(flat_exp, diff_at)}" act="{_snip(flat_rb, diff_at)}"'


def wait_for_keyboard_idle(cua_mod: Any, min_idle_ms: int = 350, max_wait_s: float = 1.2) -> bool:
    if not is_live_win32():
        return True
    get_idle = getattr(cua_mod, "get_idle_ms", None)
    if not callable(get_idle):
        return True
    try:
        if int(get_idle() or 0) >= min_idle_ms:
            return True
    except Exception:
        return True
    deadline = time.monotonic() + max_wait_s
    while time.monotonic() < deadline:
        time.sleep(0.04)
        try:
            if int(get_idle() or 0) >= min_idle_ms:
                return True
        except Exception:
            return True
    try:
        return int(get_idle() or 0) >= min_idle_ms
    except Exception:
        return True


def normalize_window_title_full(raw: str) -> str:
    s = (raw or "").strip()
    if s.startswith(")"):
        return s.lower()
    if s.startswith("("):
        close_idx = s.find(")")
        if close_idx > 1:
            inside = s[1:close_idx]
            if all(ch.isdigit() or ch in ".,+" for ch in inside):
                s = s[close_idx + 1 :].strip()
    return s.lower()


def normalize_window_title_for_tab_match(raw: str) -> str:
    return normalize_window_title_full(raw)[:64]


def _split_ellipsis_title(normalized: str) -> tuple[str, str] | None:
    for sep in ("…", "..."):
        idx = normalized.find(sep)
        if idx >= 0:
            return (normalized[:idx].strip(), normalized[idx + len(sep) :].strip())
    return None


def titles_match_for_tab_guard(a_raw: str, b_raw: str) -> bool:
    """Ellipsis-aware title equivalence (handles Vivaldi/Chromium middle-ellipsized titles and 64-char prefixes)."""
    a = normalize_window_title_full(a_raw)
    b = normalize_window_title_full(b_raw)
    if not a or not b:
        return False
    if a == b:
        return True
    sp_a = _split_ellipsis_title(a)
    if sp_a is not None and sp_a[0]:
        pre, suf = sp_a
        if b.startswith(pre) and (not suf or b.endswith(suf) or suf in b):
            return True
    sp_b = _split_ellipsis_title(b)
    if sp_b is not None and sp_b[0]:
        pre, suf = sp_b
        if a.startswith(pre) and (not suf or a.endswith(suf) or suf in a):
            return True
    if min(len(a), len(b)) >= 48 and (a.startswith(b) or b.startswith(a)):
        return True
    return False


def lines_to_wheel_delta(raw_lines: int) -> int:
    val = int(raw_lines)
    if val == 0:
        return 0
    if abs(val) >= 60:
        return val
    sign = 1 if val > 0 else -1
    return sign * max(120, abs(val) * 60)


class FocusStealPreventer:
    """Restores prior foreground HWND if a background action unexpectedly steals focus while user is idle."""

    def __init__(self, coordinator: Any = None) -> None:
        self._lock = threading.Lock()
        self._coord = coordinator
        self._thread_epochs = threading.local()
        self._token = 0
        self._tokens_by_pid: dict[int, int] = {}
        self._timers_by_pid: dict[int, list[threading.Timer]] = {}

    @staticmethod
    def _cursor_moved(cua_mod: Any, start_pos: tuple[int, int] | None) -> bool:
        if start_pos is None:
            return False
        get_pos = getattr(cua_mod, "get_cursor_pos", None)
        if not callable(get_pos):
            return False
        try:
            cur = get_pos()
            return cur is not None and math.hypot(cur[0] - start_pos[0], cur[1] - start_pos[1]) > 10.0
        except Exception:
            return False

    @staticmethod
    def _hwnd_matches_target(hwnd: int, target_hwnd: int, target_pid: int) -> bool:
        if not hwnd:
            return False
        if hwnd == target_hwnd:
            return True
        if target_pid > 0 and is_live_win32():
            try:
                pid = ctypes.c_ulong(0)
                ctypes.windll.user32.GetWindowThreadProcessId(ctypes.wintypes.HWND(hwnd), ctypes.byref(pid))
                return int(pid.value) == target_pid
            except Exception:
                return False
        return False

    def capture_before(self, target_hwnd: int, cua_mod: Any, target_pid: int = 0) -> tuple[int, tuple[int, int] | None]:
        if self._coord is not None:
            try:
                self._thread_epochs.value = (int(target_pid or 0), self._coord.current_epochs(int(target_pid or 0)))
            except Exception:
                self._thread_epochs.value = None
        get_fg = getattr(cua_mod, "get_foreground_window", None)
        get_pos = getattr(cua_mod, "get_cursor_pos", None)
        if not callable(get_fg):
            return (0, None)
        try:
            prev_fg = int(get_fg() or 0)
        except Exception:
            return (0, None)
        if not prev_fg or prev_fg == int(target_hwnd):
            return (0, None)
        pos = None
        if callable(get_pos):
            try:
                pos = get_pos()
            except Exception:
                pos = None
        return (prev_fg, pos)

    @staticmethod
    def _user_intervened(cua_mod: Any, start_pos: tuple[int, int] | None) -> bool:
        if FocusStealPreventer._cursor_moved(cua_mod, start_pos):
            return True
        get_idle = getattr(cua_mod, "get_idle_ms", None)
        if callable(get_idle):
            try:
                if int(get_idle()) < 260:
                    return True
            except Exception:
                pass
        return False

    def _epochs_still_current(self, target_pid: int, expected_epochs: tuple[int, int] | None) -> bool:
        if self._coord is None or expected_epochs is None:
            return True
        try:
            return self._coord.current_epochs(int(target_pid or 0)) == expected_epochs
        except Exception:
            return True

    def restore_if_stolen(
        self,
        prev_fg: int,
        start_pos: tuple[int, int] | None,
        target_hwnd: int,
        target_pid: int,
        cua_mod: Any,
        schedule_trailing: bool = True,
    ) -> None:
        if not prev_fg or prev_fg == int(target_hwnd):
            return
        get_fg = getattr(cua_mod, "get_foreground_window", None)
        restore_fg = getattr(cua_mod, "restore_foreground_window", None)
        if not callable(get_fg) or not callable(restore_fg):
            return

        expected_epochs: tuple[int, int] | None = None
        if self._coord is not None:
            snap = getattr(self._thread_epochs, "value", None)
            if isinstance(snap, tuple) and len(snap) == 2 and snap[0] == int(target_pid or 0):
                expected_epochs = snap[1]
            else:
                try:
                    expected_epochs = self._coord.current_epochs(int(target_pid or 0))
                except Exception:
                    expected_epochs = None

        pid_key = int(target_pid or 0)

        def _check(expected_token: int | None = None, exp_ep: tuple[int, int] | None = expected_epochs) -> None:
            if expected_token is not None:
                with self._lock:
                    if self._tokens_by_pid.get(pid_key) != expected_token:
                        return
            try:
                cur_fg = int(get_fg() or 0)
            except Exception:
                return
            if cur_fg == prev_fg or not self._hwnd_matches_target(cur_fg, int(target_hwnd), int(target_pid)):
                return
            if not self._epochs_still_current(target_pid, exp_ep):
                return
            if self._user_intervened(cua_mod, start_pos):
                return
            try:
                restore_fg(prev_fg)
            except Exception:
                pass

        _check()
        if schedule_trailing and is_live_win32():
            with self._lock:
                self._token += 1
                tok = self._token
                self._tokens_by_pid[pid_key] = tok
                alive = [t for t in self._timers_by_pid.get(pid_key, []) if t.is_alive()]
                for delay_s in (0.045, 0.14):
                    timer = threading.Timer(delay_s, _check, args=(tok, expected_epochs))
                    timer.daemon = True
                    timer.start()
                    alive.append(timer)
                self._timers_by_pid[pid_key] = alive

    def disarm(self, pid: int | None = None) -> None:
        with self._lock:
            self._token += 1
            if pid is not None:
                pid_key = int(pid or 0)
                self._tokens_by_pid.pop(pid_key, None)
                for timer in self._timers_by_pid.pop(pid_key, []):
                    timer.cancel()
            else:
                self._tokens_by_pid.clear()
                for timers in self._timers_by_pid.values():
                    for timer in timers:
                        timer.cancel()
                self._timers_by_pid.clear()


def cascade_window_if_overlapping(wid: int, sibling_count: int) -> bool:
    """Gently offset a newly spawned browser window (+48x, +36y per sibling) without activating it."""
    if sibling_count <= 0 or not is_live_win32():
        return False
    try:
        user32 = ctypes.windll.user32
        hwnd = ctypes.wintypes.HWND(int(wid))
        rect = ctypes.wintypes.RECT()
        if not user32.GetWindowRect(hwnd, ctypes.byref(rect)):
            return False
        w = max(100, int(rect.right - rect.left))
        h = max(100, int(rect.bottom - rect.top))
        vx = int(user32.GetSystemMetrics(76))
        vy = int(user32.GetSystemMetrics(77))
        vw = int(user32.GetSystemMetrics(78)) or 1920
        vh = int(user32.GetSystemMetrics(79)) or 1080
        step = min(4, max(1, int(sibling_count)))
        new_x = max(vx, min(vx + vw - min(w, vw), int(rect.left) + step * 48))
        new_y = max(vy, min(vy + vh - min(h, vh), int(rect.top) + step * 36))
        if abs(new_x - int(rect.left)) < 8 and abs(new_y - int(rect.top)) < 8:
            return False
        SWP_NOSIZE = 0x0001
        SWP_NOZORDER = 0x0004
        SWP_NOACTIVATE = 0x0010
        return bool(user32.SetWindowPos(hwnd, 0, new_x, new_y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE))
    except Exception:
        return False


def _with_thread_modifiers(user32: Any, msg_hwnd: Any, modifiers: list[str], body: Callable[[], None]) -> None:
    mod_vks = [MOD_VK[m] for m in modifiers if m in MOD_VK]
    if not mod_vks or not is_live_win32():
        body()
        return
    attached = False
    cur_tid = 0
    tgt_tid = 0
    orig_kb = (ctypes.c_ubyte * 256)()
    restored = False
    try:
        kernel32 = getattr(ctypes.windll, "kernel32", None)
        if kernel32 is not None:
            cur_tid = int(kernel32.GetCurrentThreadId())
            tgt_tid = int(user32.GetWindowThreadProcessId(msg_hwnd, None))
            if tgt_tid and cur_tid and tgt_tid != cur_tid:
                attached = bool(user32.AttachThreadInput(cur_tid, tgt_tid, True))
            if user32.GetKeyboardState(orig_kb):
                restored = True
                mod_kb = (ctypes.c_ubyte * 256)(*orig_kb)
                for vk in mod_vks:
                    mod_kb[vk] = 0x80
                user32.SetKeyboardState(mod_kb)
        body()
        if restored:
            # Give the target UI thread a brief window to dequeue posted mouse/key messages while modifiers are active
            time.sleep(0.025)
    finally:
        if restored:
            try:
                user32.SetKeyboardState(orig_kb)
            except Exception:
                pass
        if attached:
            try:
                user32.AttachThreadInput(cur_tid, tgt_tid, False)
            except Exception:
                pass


def win32_background_hover(cua_mod: Any, wid: int, rx: int, ry: int) -> bool:
    cua_mod.dispatch_window_action(wid, {"type": "move", "x": int(rx), "y": int(ry)})
    return True


def win32_background_click(
    cua_mod: Any, wid: int, rx: int, ry: int, button: str, double: bool, modifiers: list[str]
) -> bool:
    if not modifiers or not is_live_win32():
        payload: dict[str, Any] = {"type": "click", "x": int(rx), "y": int(ry), "button": button, "double": double}
        if modifiers:
            payload["modifiers"] = list(modifiers)
        cua_mod.dispatch_window_action(wid, payload)
        return True
    user32 = ctypes.windll.user32
    hwnd = ctypes.wintypes.HWND(int(wid))
    msg_hwnd, cx, cy, _, _, _ = cua_mod._resolve_windows_target_point_full(user32, hwnd, int(rx), int(ry))
    lp = cua_mod.pack_lparam(cx, cy)
    mod_mask = sum(_MOD_MK.get(m, 0) for m in modifiers)
    if button == "right":
        down, up, btn_mask = WM_RBUTTONDOWN, WM_RBUTTONUP, MK_RBUTTON
    elif button == "middle":
        down, up, btn_mask = WM_MBUTTONDOWN, WM_MBUTTONUP, MK_MBUTTON
    else:
        down, up, btn_mask = WM_LBUTTONDOWN, WM_LBUTTONUP, MK_LBUTTON

    def _post() -> None:
        user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, mod_mask, lp)
        user32.PostMessageW(msg_hwnd, down, btn_mask | mod_mask, lp)
        time.sleep(0.025)
        user32.PostMessageW(msg_hwnd, up, mod_mask, lp)
        if double and button == "left":
            user32.PostMessageW(msg_hwnd, WM_LBUTTONDBLCLK, btn_mask | mod_mask, lp)
            user32.PostMessageW(msg_hwnd, WM_LBUTTONUP, mod_mask, lp)

    _with_thread_modifiers(user32, msg_hwnd, modifiers, _post)
    return True


def win32_background_scroll(cua_mod: Any, wid: int, rx: int, ry: int, dy_lines: int, dx_lines: int) -> bool:
    if dy_lines != 0:
        wheel_dy = lines_to_wheel_delta(dy_lines)
        cua_mod.dispatch_window_action(wid, {"type": "scroll", "x": int(rx), "y": int(ry), "delta": wheel_dy})
    if dx_lines != 0:
        wheel_dx = -lines_to_wheel_delta(dx_lines)
        if is_live_win32() and hasattr(cua_mod, "_resolve_windows_target_point_full"):
            user32 = ctypes.windll.user32
            hwnd = ctypes.wintypes.HWND(int(wid))
            msg_hwnd, cx, cy, sx, sy, _ = cua_mod._resolve_windows_target_point_full(user32, hwnd, int(rx), int(ry))
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, cua_mod.pack_lparam(cx, cy))
            wparam = (int(wheel_dx) & 0xFFFF) << 16
            user32.PostMessageW(msg_hwnd, WM_MOUSEHWHEEL, wparam, cua_mod.pack_lparam(sx, sy))
        else:
            cua_mod.dispatch_window_action(wid, {"type": "scroll", "x": int(rx), "y": int(ry), "delta": wheel_dx, "dx": wheel_dx})
    return True


def _detect_mid_typing_physical_keystroke(
    cua_mod: Any, start_mono: float, start_cursor: tuple[int, int] | None
) -> bool:
    """Detect physical user keyboard input arriving during background PostMessageW typing."""
    elapsed_ms = (time.monotonic() - start_mono) * 1000.0
    if elapsed_ms < 25.0:
        return False
    get_idle = getattr(cua_mod, "get_idle_ms", None)
    if not callable(get_idle):
        return False
    try:
        idle_ms = int(get_idle() or 0)
    except Exception:
        return False
    if idle_ms >= 250 or idle_ms >= (elapsed_ms - 15.0):
        return False
    # PostMessageW never updates GetLastInputInfo; ignore pure mouse movement so cursor drift does not false-trigger.
    get_pos = getattr(cua_mod, "get_cursor_pos", None)
    if start_cursor is not None and callable(get_pos):
        try:
            cur_pos = get_pos()
            if cur_pos is not None and (abs(cur_pos[0] - start_cursor[0]) > 3 or abs(cur_pos[1] - start_cursor[1]) > 3):
                return False
        except Exception:
            pass
    return True


def win32_background_type_detailed(
    cua_mod: Any,
    wid: int,
    rx: int | None,
    ry: int | None,
    text: str,
    clear: bool,
    submit: bool,
    chunk_size: int = 16,
    inter_chunk_s: float = 0.004,
    shift_enter_newlines: bool = False,
    click_focus: bool = True,
    abort_on_user_typing: bool = False,
) -> tuple[bool, bool]:
    if not is_live_win32() or not hasattr(cua_mod, "_resolve_windows_target_point_full"):
        payload: dict[str, Any] = {"type": "set_value", "value": text, "clear": clear, "submit": submit}
        if shift_enter_newlines:
            payload["shift_enter_newlines"] = True
        if rx is not None and ry is not None:
            payload["x"] = int(rx)
            payload["y"] = int(ry)
        cua_mod.dispatch_window_action(wid, payload)
        return (True, False)
    user32 = ctypes.windll.user32
    hwnd = ctypes.wintypes.HWND(int(wid))
    if rx is not None and ry is not None:
        msg_hwnd, cx, cy, _, _, cls_name = cua_mod._resolve_windows_target_point_full(user32, hwnd, int(rx), int(ry))
        if click_focus:
            lp = cua_mod.pack_lparam(cx, cy)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, lp)
            user32.PostMessageW(msg_hwnd, WM_LBUTTONDOWN, MK_LBUTTON, lp)
            user32.PostMessageW(msg_hwnd, WM_LBUTTONUP, 0, lp)
            time.sleep(0.04)
    else:
        msg_hwnd = hwnd
        cls_name = ""
    if clear:
        cua_mod._send_windows_key_chord(user32, msg_hwnd, ord("A"), ["ctrl"], cls_name=cls_name)
        time.sleep(0.028)
        user32.PostMessageW(msg_hwnd, WM_KEYDOWN, VK_BACK, 0)
        user32.PostMessageW(msg_hwnd, WM_KEYUP, VK_BACK, 0)
        time.sleep(0.025)
    normalized = (text or "").replace("\r\n", "\n").replace("\r", "\n")
    is_long = len(normalized) > 40 or ("\n" in normalized)
    start_mono = time.monotonic()
    get_pos = getattr(cua_mod, "get_cursor_pos", None)
    try:
        start_cursor = get_pos() if callable(get_pos) else None
    except Exception:
        start_cursor = None
    user_typed_during = False
    sent_in_chunk = 0
    for idx, ch in enumerate(normalized):
        if idx > 0 and sent_in_chunk == 0 and _detect_mid_typing_physical_keystroke(cua_mod, start_mono, start_cursor):
            user_typed_during = True
            if abort_on_user_typing:
                return (False, True)
        if ch == "\n":
            if shift_enter_newlines and hasattr(cua_mod, "_send_windows_key_chord"):
                cua_mod._send_windows_key_chord(user32, msg_hwnd, VK_RETURN, ["shift"], cls_name=cls_name)
            else:
                user32.PostMessageW(msg_hwnd, WM_KEYDOWN, VK_RETURN, 0)
                user32.PostMessageW(msg_hwnd, WM_KEYUP, VK_RETURN, 0)
            sent_in_chunk = 0
            time.sleep(max(0.015, inter_chunk_s))
            continue
        if ch == "\t":
            user32.PostMessageW(msg_hwnd, WM_KEYDOWN, VK_TAB, 0)
            user32.PostMessageW(msg_hwnd, WM_KEYUP, VK_TAB, 0)
            sent_in_chunk = 0
            time.sleep(max(0.012, inter_chunk_s))
            continue
        raw = ch.encode("utf-16-le")
        for off in range(0, len(raw), 2):
            unit = int.from_bytes(raw[off : off + 2], "little")
            user32.PostMessageW(msg_hwnd, WM_CHAR, unit, 0)
        sent_in_chunk += 1
        if is_long and chunk_size > 0 and sent_in_chunk >= chunk_size:
            sent_in_chunk = 0
            time.sleep(inter_chunk_s)
    if _detect_mid_typing_physical_keystroke(cua_mod, start_mono, start_cursor):
        user_typed_during = True
        if abort_on_user_typing:
            return (False, True)
    if submit:
        time.sleep(0.05)
        user32.PostMessageW(msg_hwnd, WM_KEYDOWN, VK_RETURN, 0)
        user32.PostMessageW(msg_hwnd, WM_KEYUP, VK_RETURN, 0)
    return (True, user_typed_during)


def win32_background_type(
    cua_mod: Any,
    wid: int,
    rx: int | None,
    ry: int | None,
    text: str,
    clear: bool,
    submit: bool,
    chunk_size: int = 16,
    inter_chunk_s: float = 0.004,
    shift_enter_newlines: bool = False,
    click_focus: bool = True,
) -> bool:
    ok, _ = win32_background_type_detailed(
        cua_mod,
        wid,
        rx,
        ry,
        text,
        clear=clear,
        submit=submit,
        chunk_size=chunk_size,
        inter_chunk_s=inter_chunk_s,
        shift_enter_newlines=shift_enter_newlines,
        click_focus=click_focus,
        abort_on_user_typing=False,
    )
    return ok


def win32_background_drag(
    cua_mod: Any, wid: int, fx: int, fy: int, tx: int, ty: int, button: str, steps: int, modifiers: list[str]
) -> bool:
    payload: dict[str, Any] = {
        "type": "drag",
        "from_x": int(fx),
        "from_y": int(fy),
        "to_x": int(tx),
        "to_y": int(ty),
        "button": button,
        "steps": max(1, min(40, int(steps))),
    }
    if not modifiers or not is_live_win32():
        if modifiers:
            payload["modifiers"] = list(modifiers)
        cua_mod.dispatch_window_action(wid, payload)
        return True
    user32 = ctypes.windll.user32
    hwnd = ctypes.wintypes.HWND(int(wid))
    msg_hwnd, _, _, _, _, _ = cua_mod._resolve_windows_target_point_full(user32, hwnd, int(fx), int(fy))
    _with_thread_modifiers(user32, msg_hwnd, modifiers, lambda: cua_mod.dispatch_window_action(wid, payload))
    return True


def win32_background_path(
    cua_mod: Any,
    wid: int,
    points_rel: list[tuple[int, int]],
    button: str,
    steps_per_segment: int,
    modifiers: list[str],
    linear: bool = True,
) -> bool:
    if len(points_rel) < 2:
        return False
    if len(points_rel) == 2 and linear:
        return win32_background_drag(
            cua_mod, wid, points_rel[0][0], points_rel[0][1], points_rel[1][0], points_rel[1][1], button, steps_per_segment, modifiers
        )
    if not is_live_win32() or not hasattr(cua_mod, "_resolve_windows_target_point_full"):
        if len(points_rel) == 2:
            return win32_background_drag(
                cua_mod, wid, points_rel[0][0], points_rel[0][1], points_rel[1][0], points_rel[1][1], button, steps_per_segment, modifiers
            )
        payload: dict[str, Any] = {
            "type": "stroke",
            "points": [[int(x), int(y)] for x, y in points_rel],
            "button": button,
            "steps_per_segment": max(1, min(40, int(steps_per_segment))),
        }
        if modifiers:
            payload["modifiers"] = list(modifiers)
        cua_mod.dispatch_window_action(wid, payload)
        return True
    user32 = ctypes.windll.user32
    hwnd = ctypes.wintypes.HWND(int(wid))
    fx, fy = int(points_rel[0][0]), int(points_rel[0][1])
    msg_hwnd, cx0, cy0, sx0, sy0, _ = cua_mod._resolve_windows_target_point_full(user32, hwnd, fx, fy)
    mod_mask = sum(_MOD_MK.get(m, 0) for m in modifiers)
    if button == "right":
        down, up, btn_mask = WM_RBUTTONDOWN, WM_RBUTTONUP, MK_RBUTTON
    elif button == "middle":
        down, up, btn_mask = WM_MBUTTONDOWN, WM_MBUTTONUP, MK_MBUTTON
    else:
        down, up, btn_mask = WM_LBUTTONDOWN, WM_LBUTTONUP, MK_LBUTTON
    off_x, off_y = cx0 - fx, cy0 - fy
    samples = build_stroke_samples([(int(x), int(y)) for x, y in points_rel], steps_per_segment=steps_per_segment, linear=linear)

    def _post() -> None:
        lp0 = cua_mod.pack_lparam(cx0, cy0)
        user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, mod_mask, lp0)
        time.sleep(0.018)
        user32.PostMessageW(msg_hwnd, down, btn_mask | mod_mask, lp0)
        time.sleep(0.020)
        last_lp = lp0
        for rx, ry in samples:
            last_lp = cua_mod.pack_lparam(int(rx) + off_x, int(ry) + off_y)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, btn_mask | mod_mask, last_lp)
            time.sleep(0.008)
        time.sleep(0.022)
        user32.PostMessageW(msg_hwnd, up, mod_mask, last_lp)

    _with_thread_modifiers(user32, msg_hwnd, modifiers, _post)
    return True


def _extract_exe_from_command(cmd_template: str) -> str | None:
    text = (cmd_template or "").strip()
    if not text:
        return None
    if text.startswith('"'):
        end = text.find('"', 1)
        if end > 1:
            cand = text[1:end].strip()
            return cand if Path(cand).is_file() else None
    parts = text.split()
    return parts[0] if (parts and Path(parts[0]).is_file()) else None


def resolve_windows_default_browser(cua_mod: Any | None = None) -> str:
    if sys.platform == "win32":
        try:
            import winreg

            with winreg.OpenKey(
                winreg.HKEY_CURRENT_USER,
                r"Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https\UserChoice",
            ) as uc:
                prog_id, _ = winreg.QueryValueEx(uc, "ProgId")
            if prog_id:
                for hive, sub in (
                    (winreg.HKEY_CLASSES_ROOT, rf"{prog_id}\shell\open\command"),
                    (winreg.HKEY_CURRENT_USER, rf"Software\Classes\{prog_id}\shell\open\command"),
                ):
                    try:
                        with winreg.OpenKey(hive, sub) as ck:
                            cmd_val, _ = winreg.QueryValueEx(ck, None)
                        exe = _extract_exe_from_command(str(cmd_val))
                        if exe:
                            return exe
                    except OSError:
                        continue
        except Exception:
            pass
    if cua_mod is not None and hasattr(cua_mod, "list_windows"):
        try:
            for win in cua_mod.list_windows():
                app_low = str(win.get("app") or "").strip().lower()
                if app_low in {"chrome", "vivaldi", "brave", "firefox", "msedge"}:
                    return app_low
        except Exception:
            pass
    return "msedge"


def _extract_window_id(res: Any) -> int | None:
    if not isinstance(res, dict):
        return None
    wid = res.get("window_id")
    if wid:
        return int(wid)
    nested = res.get("window")
    if isinstance(nested, dict) and nested.get("window_id"):
        return int(nested["window_id"])
    return None


def validate_open_url(url: str | None) -> str:
    clean = (url or "").strip() or "about:blank"
    if clean.startswith("-") or any(ch in clean for ch in ("\r", "\n", "\x00")):
        raise ValueError("open_url must not start with '-' or contain control characters")
    if not re.match(r"^(https?://|about:blank$)", clean, re.IGNORECASE):
        raise ValueError("open_url must start with http://, https://, or equal about:blank")
    return "about:blank" if clean.lower() == "about:blank" else clean


def validate_open_app(app_hint: str | None) -> str:
    clean = (app_hint or "").strip()
    if not clean or clean.startswith("-") or any(ch in clean for ch in ("\r", "\n", "\x00")):
        raise ValueError("open_app must be a non-empty app name or path without leading '-' or control characters")
    return clean


def open_url_background(cua_mod: Any, url: str | None = None, app_hint: str | None = None) -> int | None:
    clean = validate_open_url(url)
    validated_app = validate_open_app(app_hint) if (app_hint is not None and str(app_hint).strip()) else None
    if hasattr(cua_mod, "open_browser_window"):
        browser = validated_app or resolve_windows_default_browser(cua_mod)
        try:
            res = cua_mod.open_browser_window(browser, url=clean, isolated=False)
            return _extract_window_id(res)
        except Exception:
            if browser != "msedge":
                res = cua_mod.open_browser_window("msedge", url=clean, isolated=False)
                return _extract_window_id(res)
            raise
    if sys.platform == "darwin":
        subprocess.run(["/usr/bin/open", "-g", "--", clean], capture_output=True, timeout=10, check=False)
    return None
