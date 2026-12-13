#!/usr/bin/env python3
"""Tier 4 HID-idle-gated Win32 SendInput foreground assist."""

from __future__ import annotations

import ctypes
import ctypes.wintypes
import sys
import time
from typing import Any, Callable


VK_TAB = 0x09
VK_RETURN = 0x0D
VK_SHIFT = 0x10
VK_CONTROL = 0x11
VK_MENU = 0x12
VK_LWIN = 0x5B

INPUT_MOUSE = 0
INPUT_KEYBOARD = 1
KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_UNICODE = 0x0004
MOUSEEVENTF_MOVE = 0x0001
MOUSEEVENTF_LEFTDOWN = 0x0002
MOUSEEVENTF_LEFTUP = 0x0004
MOUSEEVENTF_RIGHTDOWN = 0x0008
MOUSEEVENTF_RIGHTUP = 0x0010
MOUSEEVENTF_MIDDLEDOWN = 0x0020
MOUSEEVENTF_MIDDLEUP = 0x0040
MOUSEEVENTF_WHEEL = 0x0800
MOUSEEVENTF_HWHEEL = 0x01000
MOUSEEVENTF_VIRTUALDESK = 0x4000
MOUSEEVENTF_ABSOLUTE = 0x8000

SM_XVIRTUALSCREEN = 76
SM_YVIRTUALSCREEN = 77
SM_CXVIRTUALSCREEN = 78
SM_CYVIRTUALSCREEN = 79

MOD_VK: dict[str, int] = {"ctrl": VK_CONTROL, "shift": VK_SHIFT, "alt": VK_MENU, "win": VK_LWIN, "cmd": VK_LWIN}


class _MOUSEINPUT(ctypes.Structure):
    _fields_ = [
        ("dx", ctypes.c_long),
        ("dy", ctypes.c_long),
        ("mouseData", ctypes.c_uint32),
        ("dwFlags", ctypes.c_uint32),
        ("time", ctypes.c_uint32),
        ("dwExtraInfo", ctypes.c_size_t),
    ]


class _KEYBDINPUT(ctypes.Structure):
    _fields_ = [
        ("wVk", ctypes.c_uint16),
        ("wScan", ctypes.c_uint16),
        ("dwFlags", ctypes.c_uint32),
        ("time", ctypes.c_uint32),
        ("dwExtraInfo", ctypes.c_size_t),
    ]


class _HARDWAREINPUT(ctypes.Structure):
    _fields_ = [("uMsg", ctypes.c_uint32), ("wParamL", ctypes.c_uint16), ("wParamH", ctypes.c_uint16)]


class _INPUT_UNION(ctypes.Union):
    _fields_ = [("mi", _MOUSEINPUT), ("ki", _KEYBDINPUT), ("hi", _HARDWAREINPUT)]


class _INPUT(ctypes.Structure):
    _fields_ = [("type", ctypes.c_uint32), ("union", _INPUT_UNION)]


def is_live_win32() -> bool:
    return sys.platform == "win32" and hasattr(ctypes, "windll") and isinstance(
        getattr(ctypes.windll, "user32", None), getattr(ctypes, "WinDLL", object)
    )


def _send_inputs(inputs: list[_INPUT]) -> bool:
    if not inputs or not is_live_win32():
        return False
    arr = (_INPUT * len(inputs))(*inputs)
    sent = int(ctypes.windll.user32.SendInput(len(inputs), arr, ctypes.sizeof(_INPUT)))
    return sent == len(inputs)


def _mouse_flags(button: str) -> tuple[int, int]:
    if button == "right":
        return (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP)
    if button == "middle":
        return (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP)
    return (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP)


def sendinput_click(
    abs_x: int, abs_y: int, button: str = "left", double: bool = False, modifiers: list[str] | None = None
) -> bool:
    if not is_live_win32():
        return False
    ctypes.windll.user32.SetCursorPos(int(abs_x), int(abs_y))
    time.sleep(0.015)
    mod_vks = [MOD_VK[m] for m in (modifiers or []) if m in MOD_VK]
    down_f, up_f = _mouse_flags(button)
    if mod_vks:
        _send_inputs([_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(vk, 0, 0, 0, 0))) for vk in mod_vks])
    try:
        pairs = 2 if (double and button == "left") else 1
        for idx in range(pairs):
            if not _send_inputs([_INPUT(INPUT_MOUSE, _INPUT_UNION(mi=_MOUSEINPUT(0, 0, 0, down_f, 0, 0)))]):
                return False
            time.sleep(0.022)
            if not _send_inputs([_INPUT(INPUT_MOUSE, _INPUT_UNION(mi=_MOUSEINPUT(0, 0, 0, up_f, 0, 0)))]):
                return False
            if idx + 1 < pairs:
                time.sleep(0.05)
        return True
    finally:
        if mod_vks:
            _send_inputs([_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(vk, 0, KEYEVENTF_KEYUP, 0, 0))) for vk in reversed(mod_vks)])


def sendinput_scroll(abs_x: int, abs_y: int, wheel_dy: int, wheel_dx: int) -> bool:
    if not is_live_win32():
        return False
    ctypes.windll.user32.SetCursorPos(int(abs_x), int(abs_y))
    time.sleep(0.015)
    ok = True
    if wheel_dy != 0:
        ok = _send_inputs([_INPUT(INPUT_MOUSE, _INPUT_UNION(mi=_MOUSEINPUT(0, 0, int(wheel_dy) & 0xFFFFFFFF, MOUSEEVENTF_WHEEL, 0, 0)))]) and ok
    if wheel_dx != 0:
        ok = _send_inputs([_INPUT(INPUT_MOUSE, _INPUT_UNION(mi=_MOUSEINPUT(0, 0, int(wheel_dx) & 0xFFFFFFFF, MOUSEEVENTF_HWHEEL, 0, 0)))]) and ok
    return ok


def _get_live_cursor_pos() -> tuple[int, int] | None:
    if not is_live_win32():
        return None
    pt = ctypes.wintypes.POINT()
    if ctypes.windll.user32.GetCursorPos(ctypes.byref(pt)):
        return (int(pt.x), int(pt.y))
    return None


def build_stroke_samples(
    points: list[tuple[int, int]],
    steps_per_segment: int = 10,
    max_total_steps: int = 240,
    linear: bool = True,
) -> list[tuple[int, int]]:
    if len(points) < 2:
        return []
    seg_count = len(points) - 1
    per_seg = max(1, min(40, min(int(steps_per_segment), max(1, int(max_total_steps) // seg_count))))
    use_ease = (not linear) and seg_count == 1
    out: list[tuple[int, int]] = []
    for seg_idx in range(seg_count):
        ax, ay = points[seg_idx]
        bx, by = points[seg_idx + 1]
        for s in range(1, per_seg + 1):
            t = float(s) / float(per_seg)
            frac = (t * t * t * (t * (t * 6.0 - 15.0) + 10.0)) if use_ease else t
            out.append((int(round(ax + (bx - ax) * frac)), int(round(ay + (by - ay) * frac))))
    return out


def _get_virtual_screen_metrics() -> tuple[int, int, int, int]:
    user32 = ctypes.windll.user32
    return (
        int(user32.GetSystemMetrics(SM_XVIRTUALSCREEN)),
        int(user32.GetSystemMetrics(SM_YVIRTUALSCREEN)),
        int(user32.GetSystemMetrics(SM_CXVIRTUALSCREEN)),
        int(user32.GetSystemMetrics(SM_CYVIRTUALSCREEN)),
    )


def _sendinput_move_abs(abs_x: int, abs_y: int, metrics: tuple[int, int, int, int] | None = None) -> bool:
    if not is_live_win32():
        return False
    user32 = ctypes.windll.user32
    vx, vy, vw, vh = metrics if metrics is not None else _get_virtual_screen_metrics()
    if vw > 1 and vh > 1:
        nx = max(0, min(65535, int(round(((int(abs_x) - vx) * 65535.0) / float(vw - 1)))))
        ny = max(0, min(65535, int(round(((int(abs_y) - vy) * 65535.0) / float(vh - 1)))))
        flags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK
        if _send_inputs([_INPUT(INPUT_MOUSE, _INPUT_UNION(mi=_MOUSEINPUT(nx, ny, 0, flags, 0, 0)))]):
            return True
    user32.SetCursorPos(int(abs_x), int(abs_y))
    return True


def sendinput_path(
    points_abs: list[tuple[int, int]],
    button: str = "left",
    steps_per_segment: int = 6,
    modifiers: list[str] | None = None,
    linear: bool = True,
) -> bool:
    if len(points_abs) < 2 or not is_live_win32():
        return False
    samples = build_stroke_samples(points_abs, steps_per_segment=steps_per_segment, linear=linear)
    if not samples:
        return False
    mod_vks = [MOD_VK[m] for m in (modifiers or []) if m in MOD_VK]
    down_f, up_f = _mouse_flags(button)
    metrics = _get_virtual_screen_metrics()
    start_pt = (int(points_abs[0][0]), int(points_abs[0][1]))
    _sendinput_move_abs(start_pt[0], start_pt[1], metrics=metrics)
    last_inj = start_pt
    is_multi = len(points_abs) > 2 or len(samples) > 20
    step_sleep = 0.008 if is_multi else 0.015
    time.sleep(0.02)
    if mod_vks:
        _send_inputs([_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(vk, 0, 0, 0, 0))) for vk in mod_vks])
    try:
        if not _send_inputs([_INPUT(INPUT_MOUSE, _INPUT_UNION(mi=_MOUSEINPUT(0, 0, 0, down_f, 0, 0)))]):
            return False
        time.sleep(0.018 if is_multi else 0.03)
        for ix, iy in samples:
            cur = _get_live_cursor_pos()
            if cur is not None and (abs(cur[0] - last_inj[0]) > 14 or abs(cur[1] - last_inj[1]) > 14):
                _send_inputs([_INPUT(INPUT_MOUSE, _INPUT_UNION(mi=_MOUSEINPUT(0, 0, 0, up_f, 0, 0)))])
                return False
            _sendinput_move_abs(ix, iy, metrics=metrics)
            last_inj = (ix, iy)
            time.sleep(step_sleep)
        time.sleep(0.022 if is_multi else 0.035)
        return _send_inputs([_INPUT(INPUT_MOUSE, _INPUT_UNION(mi=_MOUSEINPUT(0, 0, 0, up_f, 0, 0)))])
    finally:
        if mod_vks:
            _send_inputs([_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(vk, 0, KEYEVENTF_KEYUP, 0, 0))) for vk in reversed(mod_vks)])


def sendinput_drag(
    from_abs: tuple[int, int],
    to_abs: tuple[int, int],
    button: str = "left",
    steps: int = 10,
    modifiers: list[str] | None = None,
) -> bool:
    return sendinput_path([from_abs, to_abs], button=button, steps_per_segment=steps, modifiers=modifiers)


def sendinput_key_chord(cua_mod: Any, key_spec: str, hold_ms: int = 0) -> bool:
    if not is_live_win32():
        return False
    parse_chord = getattr(cua_mod, "_parse_key_chord", None)
    resolve_vk = getattr(cua_mod, "_resolve_windows_vk", None)
    if not callable(parse_chord) or not callable(resolve_vk):
        return False
    mods, tok = parse_chord(key_spec)
    vk_code, implicit = resolve_vk(ctypes.windll.user32, tok)
    mod_vks = [MOD_VK[m] for m in dict.fromkeys([*mods, *implicit]) if m in MOD_VK]
    clamped_hold = max(0, min(3000, int(hold_ms or 0)))
    if clamped_hold > 0:
        down_seq = [_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(vk, 0, 0, 0, 0))) for vk in mod_vks]
        down_seq.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(int(vk_code), 0, 0, 0, 0))))
        up_seq = [_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(int(vk_code), 0, KEYEVENTF_KEYUP, 0, 0)))]
        up_seq.extend(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(vk, 0, KEYEVENTF_KEYUP, 0, 0))) for vk in reversed(mod_vks))
        if not _send_inputs(down_seq):
            return False
        try:
            time.sleep(clamped_hold / 1000.0)
        finally:
            _send_inputs(up_seq)
        return True
    seq = [_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(vk, 0, 0, 0, 0))) for vk in mod_vks]
    seq.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(int(vk_code), 0, 0, 0, 0))))
    seq.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(int(vk_code), 0, KEYEVENTF_KEYUP, 0, 0))))
    seq.extend(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(vk, 0, KEYEVENTF_KEYUP, 0, 0))) for vk in reversed(mod_vks))
    return _send_inputs(seq)


def sendinput_unicode_text(text: str, shift_enter_newlines: bool = False) -> bool:
    if not text:
        return True
    if not is_live_win32():
        return False
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    batch: list[_INPUT] = []
    for ch in normalized:
        if ch == "\n":
            if shift_enter_newlines:
                batch.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(VK_SHIFT, 0, 0, 0, 0))))
            batch.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(VK_RETURN, 0, 0, 0, 0))))
            batch.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(VK_RETURN, 0, KEYEVENTF_KEYUP, 0, 0))))
            if shift_enter_newlines:
                batch.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(VK_SHIFT, 0, KEYEVENTF_KEYUP, 0, 0))))
            continue
        if ch == "\t":
            batch.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(VK_TAB, 0, 0, 0, 0))))
            batch.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(VK_TAB, 0, KEYEVENTF_KEYUP, 0, 0))))
            continue
        raw = ch.encode("utf-16-le")
        for off in range(0, len(raw), 2):
            unit = int.from_bytes(raw[off : off + 2], "little")
            batch.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(0, unit, KEYEVENTF_UNICODE, 0, 0))))
            batch.append(_INPUT(INPUT_KEYBOARD, _INPUT_UNION(ki=_KEYBDINPUT(0, unit, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP, 0, 0))))
    for i in range(0, len(batch), 32):
        if not _send_inputs(batch[i : i + 32]):
            return False
        time.sleep(0.004)
    return True


def is_user_hid_active(cua_mod: Any) -> bool:
    get_idle = getattr(cua_mod, "get_idle_ms", None)
    if not callable(get_idle):
        return False
    try:
        if int(get_idle()) < 350:
            time.sleep(0.45)
            return int(get_idle()) < 300
    except Exception:
        return False
    return False


def wait_for_user_input_pause(cua_mod: Any, min_idle_ms: int = 260, max_wait_s: float = 0.90) -> bool:
    get_idle = getattr(cua_mod, "get_idle_ms", None)
    if not callable(get_idle):
        return True
    try:
        if int(get_idle()) >= min_idle_ms:
            return True
    except Exception:
        return True
    deadline = time.monotonic() + max_wait_s
    while time.monotonic() < deadline:
        time.sleep(0.035)
        try:
            if int(get_idle()) >= min_idle_ms:
                return True
        except Exception:
            return True
    try:
        return int(get_idle()) >= min_idle_ms
    except Exception:
        return True


def run_tier4_foreground_assist(
    cua_mod: Any,
    wid: int,
    focus_guard: Any,
    body: Callable[[], bool],
    coordinator: Any = None,
    target_pid: int = 0,
    acquire_locks: bool = True,
) -> tuple[bool, bool, bool]:
    hid_lock = None
    pid_lock = None
    if coordinator is not None and acquire_locks:
        hid_lock = coordinator.acquire_hid_lock(timeout_s=15.0)
        if hid_lock is None:
            return (False, False, True)
        pid_lock = coordinator.acquire_pid_lock(int(target_pid or 0), timeout_s=15.0)
        if pid_lock is None:
            hid_lock.unlock()
            return (False, False, True)
    try:
        if is_user_hid_active(cua_mod):
            return (False, True, False)
        get_fg = getattr(cua_mod, "get_foreground_window", None)
        restore_fg = getattr(cua_mod, "restore_foreground_window", None)
        get_pos = getattr(cua_mod, "get_cursor_pos", None)
        set_pos = getattr(cua_mod, "set_cursor_pos", None)
        prev_fg = int(get_fg() or 0) if callable(get_fg) else 0
        orig_cursor = get_pos() if callable(get_pos) else None
        post_body_cursor: tuple[int, int] | None = None
        try:
            focus_guard.disarm(pid=int(target_pid or 0))
        except TypeError:
            focus_guard.disarm()
        try:
            if callable(restore_fg) and prev_fg != int(wid):
                restore_fg(int(wid))
                time.sleep(0.055)
            ok = bool(body())
            post_body_cursor = get_pos() if callable(get_pos) else None
            time.sleep(0.03)
            return (ok, False, False)
        finally:
            user_moved = False
            ref_pos = post_body_cursor or orig_cursor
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
                if prev_fg and prev_fg != int(wid) and callable(restore_fg):
                    try:
                        restore_fg(prev_fg)
                    except Exception:
                        pass
    finally:
        if pid_lock is not None:
            pid_lock.unlock()
        if hid_lock is not None:
            hid_lock.unlock()
