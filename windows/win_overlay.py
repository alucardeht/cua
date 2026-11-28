#!/usr/bin/env python3
"""Floating non-activating click-through virtual cursor overlay for Windows CUA."""

from __future__ import annotations

import ctypes
import ctypes.wintypes
import os
import queue
import sys
import threading
import time
from typing import Any

from PIL import Image, ImageDraw


WS_POPUP = 0x80000000
WS_EX_TOPMOST = 0x00000008
WS_EX_TRANSPARENT = 0x00000020
WS_EX_TOOLWINDOW = 0x00000080
WS_EX_LAYERED = 0x00080000
WS_EX_NOACTIVATE = 0x08000000

SW_HIDE = 0
SW_SHOWNOACTIVATE = 4
ULW_ALPHA = 0x00000002
AC_SRC_OVER = 0x00
AC_SRC_ALPHA = 0x01
WDA_EXCLUDEFROMCAPTURE = 0x00000011
PM_REMOVE = 0x0001
DIB_RGB_COLORS = 0
GW_HWNDPREV = 3
GWL_EXSTYLE = -20
DWMWA_CLOAKED = 14

CANVAS_SIZE = 72
TIP_OFFSET = 18


class _POINT(ctypes.Structure):
    _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]


class _SIZE(ctypes.Structure):
    _fields_ = [("cx", ctypes.c_long), ("cy", ctypes.c_long)]


class _RECT(ctypes.Structure):
    _fields_ = [
        ("left", ctypes.c_long),
        ("top", ctypes.c_long),
        ("right", ctypes.c_long),
        ("bottom", ctypes.c_long),
    ]


class _BLENDFUNCTION(ctypes.Structure):
    _fields_ = [
        ("BlendOp", ctypes.c_ubyte),
        ("BlendFlags", ctypes.c_ubyte),
        ("SourceConstantAlpha", ctypes.c_ubyte),
        ("AlphaFormat", ctypes.c_ubyte),
    ]


class _BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [
        ("biSize", ctypes.c_uint32),
        ("biWidth", ctypes.c_long),
        ("biHeight", ctypes.c_long),
        ("biPlanes", ctypes.c_uint16),
        ("biBitCount", ctypes.c_uint16),
        ("biCompression", ctypes.c_uint32),
        ("biSizeImage", ctypes.c_uint32),
        ("biXPelsPerMeter", ctypes.c_long),
        ("biYPelsPerMeter", ctypes.c_long),
        ("biClrUsed", ctypes.c_uint32),
        ("biClrImportant", ctypes.c_uint32),
    ]


class _WNDCLASSEXW(ctypes.Structure):
    _fields_ = [
        ("cbSize", ctypes.c_uint32),
        ("style", ctypes.c_uint32),
        ("lpfnWndProc", ctypes.c_void_p),
        ("cbClsExtra", ctypes.c_int),
        ("cbWndExtra", ctypes.c_int),
        ("hInstance", ctypes.wintypes.HINSTANCE),
        ("hIcon", ctypes.wintypes.HICON),
        ("hCursor", ctypes.wintypes.HANDLE),
        ("hbrBackground", ctypes.wintypes.HBRUSH),
        ("lpszMenuName", ctypes.wintypes.LPCWSTR),
        ("lpszClassName", ctypes.wintypes.LPCWSTR),
        ("hIconSm", ctypes.wintypes.HICON),
    ]


def render_cursor_frame_bgra(ripple_progress: float | None = None, canvas_size: int = CANVAS_SIZE) -> bytes:
    """Render an antialiased pointer + optional cyan ripple as premultiplied BGRA scaled to canvas_size."""
    out_sz = max(36, int(canvas_size))
    dpi_ratio = float(out_sz) / float(CANVAS_SIZE)
    scale = 2.0 * dpi_ratio
    sz = out_sz * 2
    tip = TIP_OFFSET * scale
    img = Image.new("RGBA", (sz, sz), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)

    if ripple_progress is not None and 0.0 <= ripple_progress < 1.0:
        radius = (6.0 + ripple_progress * 18.0) * scale
        alpha = max(0, min(255, int(round((1.0 - ripple_progress) * 0.85 * 255))))
        bbox = [tip - radius, tip - radius, tip + radius, tip + radius]
        draw.ellipse(bbox, outline=(0, 212, 255, alpha), width=max(2, int(round(5 * dpi_ratio))))

    poly = [
        (tip, tip),
        (tip + 1 * scale, tip + 19 * scale),
        (tip + 5.5 * scale, tip + 14.5 * scale),
        (tip + 9.5 * scale, tip + 22 * scale),
        (tip + 12.2 * scale, tip + 20.6 * scale),
        (tip + 8.3 * scale, tip + 13.2 * scale),
        (tip + 14.2 * scale, tip + 13.0 * scale),
    ]
    draw.polygon(poly, fill=(255, 255, 255, 255), outline=(0, 184, 242, 110))
    draw.line([*poly, poly[0]], fill=(20, 20, 20, 245), width=max(2, int(round(3 * dpi_ratio))), joint="curve")

    resampling = getattr(getattr(Image, "Resampling", Image), "LANCZOS", Image.LANCZOS)
    down = img.resize((out_sz, out_sz), resampling)
    rgba = down.tobytes()
    out = bytearray(len(rgba))
    for i in range(0, len(rgba), 4):
        r, g, b, a = rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]
        if a == 255:
            out[i], out[i + 1], out[i + 2], out[i + 3] = b, g, r, 255
        elif a > 0:
            out[i] = (b * a) // 255
            out[i + 1] = (g * a) // 255
            out[i + 2] = (r * a) // 255
            out[i + 3] = a
    return bytes(out)


def _configure_win32_overlay_prototypes(user32: Any, gdi32: Any, kernel32: Any, dwmapi: Any = None) -> None:
    """Declare explicit 64-bit-safe argtypes and restype for all Win32 overlay calls."""
    hw = ctypes.wintypes.HWND
    hdc = ctypes.wintypes.HDC
    hmod = ctypes.wintypes.HMODULE
    hinst = ctypes.wintypes.HINSTANCE
    hdesk = ctypes.wintypes.HANDLE
    hgdi = ctypes.wintypes.HGDIOBJ
    hbmp = ctypes.wintypes.HBITMAP
    bool_t = ctypes.wintypes.BOOL
    uint_t = ctypes.wintypes.UINT
    dword_t = ctypes.wintypes.DWORD

    kernel32.GetModuleHandleW.argtypes = [ctypes.wintypes.LPCWSTR]
    kernel32.GetModuleHandleW.restype = hmod

    user32.DefWindowProcW.argtypes = [hw, uint_t, ctypes.wintypes.WPARAM, ctypes.wintypes.LPARAM]
    user32.DefWindowProcW.restype = ctypes.c_ssize_t
    if hasattr(user32, "OpenDesktopW"):
        user32.OpenDesktopW.argtypes = [ctypes.wintypes.LPCWSTR, dword_t, bool_t, dword_t]
        user32.OpenDesktopW.restype = hdesk
    if hasattr(user32, "SetThreadDesktop"):
        user32.SetThreadDesktop.argtypes = [hdesk]
        user32.SetThreadDesktop.restype = bool_t
    if hasattr(user32, "CloseDesktop"):
        user32.CloseDesktop.argtypes = [hdesk]
        user32.CloseDesktop.restype = bool_t
    user32.RegisterClassExW.argtypes = [ctypes.POINTER(_WNDCLASSEXW)]
    user32.RegisterClassExW.restype = ctypes.wintypes.ATOM
    user32.UnregisterClassW.argtypes = [ctypes.wintypes.LPCWSTR, hinst]
    user32.UnregisterClassW.restype = bool_t
    user32.CreateWindowExW.argtypes = [
        dword_t, ctypes.wintypes.LPCWSTR, ctypes.wintypes.LPCWSTR, dword_t,
        ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
        hw, ctypes.wintypes.HMENU, hinst, ctypes.c_void_p,
    ]
    user32.CreateWindowExW.restype = hw
    user32.DestroyWindow.argtypes = [hw]
    user32.DestroyWindow.restype = bool_t
    user32.ShowWindow.argtypes = [hw, ctypes.c_int]
    user32.ShowWindow.restype = bool_t
    user32.GetDC.argtypes = [hw]
    user32.GetDC.restype = hdc
    user32.ReleaseDC.argtypes = [hw, hdc]
    user32.ReleaseDC.restype = ctypes.c_int
    user32.UpdateLayeredWindow.argtypes = [
        hw, hdc, ctypes.POINTER(_POINT), ctypes.POINTER(_SIZE),
        hdc, ctypes.POINTER(_POINT), ctypes.wintypes.COLORREF,
        ctypes.POINTER(_BLENDFUNCTION), dword_t,
    ]
    user32.UpdateLayeredWindow.restype = bool_t
    user32.PeekMessageW.argtypes = [ctypes.POINTER(ctypes.wintypes.MSG), hw, uint_t, uint_t, uint_t]
    user32.PeekMessageW.restype = bool_t
    user32.TranslateMessage.argtypes = [ctypes.POINTER(ctypes.wintypes.MSG)]
    user32.TranslateMessage.restype = bool_t
    user32.DispatchMessageW.argtypes = [ctypes.POINTER(ctypes.wintypes.MSG)]
    user32.DispatchMessageW.restype = ctypes.c_ssize_t
    if hasattr(user32, "SetWindowDisplayAffinity"):
        user32.SetWindowDisplayAffinity.argtypes = [hw, dword_t]
        user32.SetWindowDisplayAffinity.restype = bool_t
    if hasattr(user32, "IsWindow"):
        user32.IsWindow.argtypes = [hw]
        user32.IsWindow.restype = bool_t
    if hasattr(user32, "IsWindowVisible"):
        user32.IsWindowVisible.argtypes = [hw]
        user32.IsWindowVisible.restype = bool_t
    if hasattr(user32, "IsIconic"):
        user32.IsIconic.argtypes = [hw]
        user32.IsIconic.restype = bool_t
    if hasattr(user32, "GetWindow"):
        user32.GetWindow.argtypes = [hw, uint_t]
        user32.GetWindow.restype = hw
    if hasattr(user32, "GetWindowRect"):
        user32.GetWindowRect.argtypes = [hw, ctypes.POINTER(_RECT)]
        user32.GetWindowRect.restype = bool_t
    if hasattr(user32, "GetWindowLongW"):
        user32.GetWindowLongW.argtypes = [hw, ctypes.c_int]
        user32.GetWindowLongW.restype = ctypes.c_long
    if hasattr(user32, "GetDpiForWindow"):
        user32.GetDpiForWindow.argtypes = [hw]
        user32.GetDpiForWindow.restype = uint_t

    gdi32.CreateCompatibleDC.argtypes = [hdc]
    gdi32.CreateCompatibleDC.restype = hdc
    gdi32.DeleteDC.argtypes = [hdc]
    gdi32.DeleteDC.restype = bool_t
    gdi32.CreateDIBSection.argtypes = [
        hdc, ctypes.POINTER(_BITMAPINFOHEADER), uint_t,
        ctypes.POINTER(ctypes.c_void_p), ctypes.wintypes.HANDLE, dword_t,
    ]
    gdi32.CreateDIBSection.restype = hbmp
    gdi32.SelectObject.argtypes = [hdc, hgdi]
    gdi32.SelectObject.restype = hgdi
    gdi32.DeleteObject.argtypes = [hgdi]
    gdi32.DeleteObject.restype = bool_t
    if dwmapi is not None and hasattr(dwmapi, "DwmGetWindowAttribute"):
        dwmapi.DwmGetWindowAttribute.argtypes = [hw, dword_t, ctypes.c_void_p, dword_t]
        dwmapi.DwmGetWindowAttribute.restype = ctypes.c_long


def _is_win32_point_visible_on_target(
    user32: Any,
    target_wid: int | None,
    abs_x: int,
    abs_y: int,
    overlay_hwnd: int,
    bounds: tuple[int, int, int, int] | None = None,
    dwmapi: Any = None,
) -> bool:
    """Return True only when target_wid is visible and (abs_x, abs_y) is not occluded by any window above it."""
    if bounds is not None:
        bx, by, bw, bh = bounds
        if bw > 0 and bh > 0 and not (bx <= abs_x <= bx + bw and by <= abs_y <= by + bh):
            return False
    if not target_wid or target_wid <= 0:
        return True
    try:
        t_hwnd = ctypes.wintypes.HWND(int(target_wid))
        if not user32.IsWindow(t_hwnd) or not user32.IsWindowVisible(t_hwnd) or user32.IsIconic(t_hwnd):
            return False
        t_rect = _RECT()
        if user32.GetWindowRect(t_hwnd, ctypes.byref(t_rect)):
            if not (t_rect.left <= abs_x <= t_rect.right and t_rect.top <= abs_y <= t_rect.bottom):
                return False
        if dwmapi is None and sys.platform == "win32":
            try:
                dwmapi = ctypes.WinDLL("dwmapi", use_last_error=True)
            except Exception:
                dwmapi = None
        cur = user32.GetWindow(t_hwnd, GW_HWNDPREV)
        steps = 0
        while cur and steps < 256:
            steps += 1
            cur_int = int(cur)
            if cur_int != int(overlay_hwnd) and cur_int != int(target_wid) and user32.IsWindowVisible(cur) and not user32.IsIconic(cur):
                ex = int(user32.GetWindowLongW(cur, GWL_EXSTYLE))
                if not (ex & WS_EX_TRANSPARENT):
                    cloaked = ctypes.c_int(0)
                    is_cloaked = False
                    if dwmapi is not None and hasattr(dwmapi, "DwmGetWindowAttribute"):
                        try:
                            if dwmapi.DwmGetWindowAttribute(cur, DWMWA_CLOAKED, ctypes.byref(cloaked), ctypes.sizeof(cloaked)) == 0:
                                is_cloaked = bool(cloaked.value)
                        except Exception:
                            pass
                    if not is_cloaked:
                        r = _RECT()
                        if user32.GetWindowRect(cur, ctypes.byref(r)):
                            if (r.right - r.left) >= 30 and (r.bottom - r.top) >= 30:
                                if r.left <= abs_x <= r.right and r.top <= abs_y <= r.bottom:
                                    return False
            cur = user32.GetWindow(cur, GW_HWNDPREV)
    except Exception:
        return True
    return True


def _is_win32_overlay_available() -> bool:
    if sys.platform != "win32" or os.environ.get("CUA_DISABLE_OVERLAY") == "1":
        return False
    user32 = getattr(getattr(ctypes, "windll", None), "user32", None)
    return bool(user32 is not None and hasattr(user32, "UpdateLayeredWindow") and hasattr(user32, "CreateWindowExW"))


class WinVirtualCursorOverlay:
    """Thread-isolated Win32 layered floating pointer excluded from screen capture and clipped against occluders."""

    def __init__(self, enabled: bool | None = None) -> None:
        self._enabled = _is_win32_overlay_available() if enabled is None else bool(enabled)
        self._lock = threading.Lock()
        self._cmd_q: queue.Queue[tuple[Any, ...]] = queue.Queue()
        self._thread: threading.Thread | None = None
        self._ready = threading.Event()
        self._init_ok = False
        self._failed = False
        self._closed = False
        self._frames_by_size: dict[int, list[bytes]] = {}

    @property
    def enabled(self) -> bool:
        return self._enabled and not self._failed

    def _frames_for_size(self, canvas_size: int) -> list[bytes]:
        sz = max(36, int(canvas_size))
        cached = self._frames_by_size.get(sz)
        if cached is not None:
            return cached
        frames = [render_cursor_frame_bgra(None, canvas_size=sz)] + [
            render_cursor_frame_bgra(f / 7.0, canvas_size=sz) for f in range(8)
        ]
        self._frames_by_size[sz] = frames
        return frames

    def _ensure_started(self) -> bool:
        if not self._enabled or self._closed or self._failed:
            return False
        with self._lock:
            if self._thread is not None and self._thread.is_alive():
                return self._init_ok
            if self._failed:
                return False
            self._frames_for_size(CANVAS_SIZE)
            self._ready.clear()
            self._init_ok = False
            th = threading.Thread(target=self._ui_loop, name="cua-win-overlay", daemon=True)
            th.start()
            self._thread = th
        self._ready.wait(timeout=1.0)
        return self._init_ok

    def move_and_pulse(
        self,
        abs_x: int,
        abs_y: int,
        click: bool = False,
        window_id: int | None = None,
        bounds: list[int] | tuple[int, int, int, int] | None = None,
    ) -> None:
        if not self._ensure_started():
            return
        norm_bounds = tuple(int(v) for v in bounds[:4]) if bounds and len(bounds) >= 4 else None
        self._cmd_q.put(("move", int(abs_x), int(abs_y), bool(click), int(window_id) if window_id else None, norm_bounds))

    def hide_now(self, window_id: int | None = None) -> None:
        with self._lock:
            th = self._thread
        if th is not None and th.is_alive():
            self._cmd_q.put(("hide", int(window_id) if window_id is not None else None))

    def close(self) -> None:
        with self._lock:
            self._closed = True
            th = self._thread
            self._thread = None
        if th is not None and th.is_alive():
            self._cmd_q.put(("quit",))
            th.join(timeout=1.5)

    def _ui_loop(self) -> None:
        user32 = ctypes.WinDLL("user32", use_last_error=True)
        gdi32 = ctypes.WinDLL("gdi32", use_last_error=True)
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        try:
            dwmapi = ctypes.WinDLL("dwmapi", use_last_error=True)
        except Exception:
            dwmapi = None
        _configure_win32_overlay_prototypes(user32, gdi32, kernel32, dwmapi)
        wndproc_t = ctypes.WINFUNCTYPE(
            ctypes.c_ssize_t, ctypes.wintypes.HWND, ctypes.c_uint32, ctypes.wintypes.WPARAM, ctypes.wintypes.LPARAM
        )

        h_desk = None
        try:
            if hasattr(user32, "OpenDesktopW"):
                h_desk = user32.OpenDesktopW("Default", 0, False, 0x01FF)
                if h_desk:
                    user32.SetThreadDesktop(h_desk)
        except Exception:
            h_desk = None

        def _wnd_proc(hwnd, msg, wp, lp):
            return user32.DefWindowProcW(hwnd, msg, wp, lp)

        proc_cb = wndproc_t(_wnd_proc)
        h_inst = kernel32.GetModuleHandleW(None)
        cls_name = f"CuaWinOverlay_{os.getpid()}_{threading.get_ident()}"
        wc = _WNDCLASSEXW()
        wc.cbSize = ctypes.sizeof(_WNDCLASSEXW)
        wc.lpfnWndProc = ctypes.cast(proc_cb, ctypes.c_void_p)
        wc.hInstance = h_inst
        wc.lpszClassName = cls_name
        reg_atom = user32.RegisterClassExW(ctypes.byref(wc))

        ex_style = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_TOOLWINDOW
        hwnd = user32.CreateWindowExW(ex_style, cls_name, "", WS_POPUP, 0, 0, CANVAS_SIZE, CANVAS_SIZE, None, None, h_inst, None)
        if not hwnd:
            if reg_atom:
                user32.UnregisterClassW(cls_name, h_inst)
            if h_desk and hasattr(user32, "CloseDesktop"):
                user32.CloseDesktop(h_desk)
            self._failed = True
            self._init_ok = False
            self._ready.set()
            return
        if hasattr(user32, "SetWindowDisplayAffinity"):
            try:
                user32.SetWindowDisplayAffinity(hwnd, WDA_EXCLUDEFROMCAPTURE)
            except Exception:
                pass

        screen_dc = user32.GetDC(None)
        mem_dc = gdi32.CreateCompatibleDC(screen_dc)
        cur_canvas_size = CANVAS_SIZE
        cur_tip_offset = TIP_OFFSET
        bits_ptr = ctypes.c_void_p()
        h_bmp = None
        old_obj = None

        def _alloc_dib(size_px: int) -> None:
            nonlocal cur_canvas_size, cur_tip_offset, bits_ptr, h_bmp, old_obj
            if h_bmp is not None and size_px == cur_canvas_size:
                return
            if old_obj and mem_dc:
                gdi32.SelectObject(mem_dc, old_obj)
                old_obj = None
            if h_bmp:
                gdi32.DeleteObject(h_bmp)
                h_bmp = None
            cur_canvas_size = size_px
            cur_tip_offset = max(8, int(round(TIP_OFFSET * (float(size_px) / float(CANVAS_SIZE)))))
            bmi = _BITMAPINFOHEADER()
            bmi.biSize = ctypes.sizeof(_BITMAPINFOHEADER)
            bmi.biWidth = size_px
            bmi.biHeight = -size_px
            bmi.biPlanes = 1
            bmi.biBitCount = 32
            bits_ptr = ctypes.c_void_p()
            h_bmp = gdi32.CreateDIBSection(mem_dc, ctypes.byref(bmi), DIB_RGB_COLORS, ctypes.byref(bits_ptr), None, 0)
            old_obj = gdi32.SelectObject(mem_dc, h_bmp) if h_bmp else None

        _alloc_dib(CANVAS_SIZE)
        blend = _BLENDFUNCTION(AC_SRC_OVER, 0, 255, AC_SRC_ALPHA)
        src_pt = _POINT(0, 0)
        self._init_ok = True
        self._ready.set()

        def _paint(x: int, y: int, frame_idx: int) -> None:
            if not bits_ptr.value:
                return
            frames = self._frames_for_size(cur_canvas_size)
            buf = frames[max(0, min(frame_idx, len(frames) - 1))]
            ctypes.memmove(bits_ptr.value, buf, len(buf))
            dst_pt = _POINT(int(x) - cur_tip_offset, int(y) - cur_tip_offset)
            sz_struct = _SIZE(cur_canvas_size, cur_canvas_size)
            user32.UpdateLayeredWindow(
                hwnd, screen_dc, ctypes.byref(dst_pt), ctypes.byref(sz_struct), mem_dc, ctypes.byref(src_pt), 0, ctypes.byref(blend), ULW_ALPHA
            )

        last_pt: tuple[int, int] | None = None
        bound_wid: int | None = None
        bound_bounds: tuple[int, int, int, int] | None = None
        visible = False
        hide_at = 0.0
        last_occ_check = 0.0
        last_occ_visible = True
        anim_steps: list[tuple[float, int, int, int]] = []
        msg = ctypes.wintypes.MSG()

        def _hide_overlay() -> None:
            nonlocal visible, last_pt, bound_wid, bound_bounds
            anim_steps.clear()
            if visible:
                user32.ShowWindow(hwnd, SW_HIDE)
                visible = False
            last_pt = None
            bound_wid = None
            bound_bounds = None

        try:
            while True:
                while user32.PeekMessageW(ctypes.byref(msg), hwnd, 0, 0, PM_REMOVE):
                    user32.TranslateMessage(ctypes.byref(msg))
                    user32.DispatchMessageW(ctypes.byref(msg))

                now = time.monotonic()
                timeout = 0.012 if anim_steps else (max(0.02, hide_at - now) if visible else 0.25)
                try:
                    cmd = self._cmd_q.get(timeout=min(0.25, timeout))
                except queue.Empty:
                    cmd = None

                if cmd is not None:
                    kind = cmd[0]
                    if kind == "quit":
                        break
                    if kind == "hide":
                        scope_wid = cmd[1] if len(cmd) > 1 else None
                        if scope_wid is None or bound_wid == scope_wid:
                            _hide_overlay()
                    elif kind == "move":
                        tx, ty, is_click, target_wid, target_bounds = int(cmd[1]), int(cmd[2]), bool(cmd[3]), cmd[4], cmd[5]
                        if not _is_win32_point_visible_on_target(user32, target_wid, tx, ty, int(hwnd), target_bounds, dwmapi=dwmapi):
                            _hide_overlay()
                            continue
                        last_occ_check = time.monotonic()
                        last_occ_visible = True

                        # Scale cursor cleanly to the target window's DPI
                        desired_sz = CANVAS_SIZE
                        if target_wid and hasattr(user32, "GetDpiForWindow"):
                            try:
                                dpi = int(user32.GetDpiForWindow(ctypes.wintypes.HWND(int(target_wid))))
                                if dpi >= 96:
                                    bucket = max(1.0, min(2.5, round((dpi / 96.0) * 4.0) / 4.0))
                                    desired_sz = int(round(CANVAS_SIZE * bucket))
                            except Exception:
                                pass
                        _alloc_dib(desired_sz)

                        # Never glide across different windows/monitors or from outside target bounds
                        switched_window = (bound_wid is not None and target_wid is not None and bound_wid != target_wid)
                        can_reuse = (not switched_window) and visible and (last_pt is not None)
                        if can_reuse and target_bounds is not None:
                            bx, by, bw, bh = target_bounds
                            if bw > 0 and bh > 0 and not (bx <= last_pt[0] <= bx + bw and by <= last_pt[1] <= by + bh):
                                can_reuse = False

                        if can_reuse and last_pt is not None:
                            sx, sy = last_pt
                        elif target_bounds is not None and target_bounds[2] > 0 and target_bounds[3] > 0:
                            bx, by, bw, bh = target_bounds
                            sx = max(bx + 6, min(bx + bw - 6, tx - 32))
                            sy = max(by + 6, min(by + bh - 6, ty + 22))
                        else:
                            sx, sy = (tx - 32, ty + 22)

                        bound_wid = target_wid
                        bound_bounds = target_bounds
                        last_pt = (tx, ty)
                        t0 = time.monotonic()
                        anim_steps.clear()
                        frames = self._frames_for_size(cur_canvas_size)
                        for i in range(1, 10):
                            frac = i / 9.0
                            ease = 1.0 - ((1.0 - frac) ** 3)
                            cx = int(round(sx + (tx - sx) * ease))
                            cy = int(round(sy + (ty - sy) * ease))
                            anim_steps.append((t0 + 0.010 * i, cx, cy, 0))
                        if is_click and len(frames) > 1:
                            r0 = t0 + 0.090
                            for f in range(1, len(frames)):
                                anim_steps.append((r0 + 0.020 * f, tx, ty, f))
                            anim_steps.append((r0 + 0.020 * len(frames), tx, ty, 0))
                        _paint(sx, sy, 0)
                        if not visible:
                            user32.ShowWindow(hwnd, SW_SHOWNOACTIVATE)
                            visible = True
                        hide_at = t0 + 2.5

                now = time.monotonic()
                while anim_steps and anim_steps[0][0] <= now:
                    _, ax, ay, fidx = anim_steps.pop(0)
                    if bound_wid and (now - last_occ_check) >= 0.06:
                        last_occ_check = now
                        last_occ_visible = _is_win32_point_visible_on_target(user32, bound_wid, ax, ay, int(hwnd), bound_bounds, dwmapi=dwmapi)
                    if bound_wid and not last_occ_visible:
                        if visible:
                            user32.ShowWindow(hwnd, SW_HIDE)
                            visible = False
                        continue
                    _paint(ax, ay, fidx)
                    if not visible:
                        user32.ShowWindow(hwnd, SW_SHOWNOACTIVATE)
                        visible = True
                if visible and not anim_steps and hide_at > 0 and now >= hide_at:
                    _hide_overlay()
        finally:
            user32.ShowWindow(hwnd, SW_HIDE)
            if old_obj and mem_dc:
                gdi32.SelectObject(mem_dc, old_obj)
            if h_bmp:
                gdi32.DeleteObject(h_bmp)
            if mem_dc:
                gdi32.DeleteDC(mem_dc)
            if screen_dc:
                user32.ReleaseDC(None, screen_dc)
            user32.DestroyWindow(hwnd)
            if reg_atom:
                user32.UnregisterClassW(cls_name, h_inst)
            if h_desk and hasattr(user32, "CloseDesktop"):
                user32.CloseDesktop(h_desk)
