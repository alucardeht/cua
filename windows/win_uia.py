#!/usr/bin/env python3
"""Persistent Windows UI Automation worker wrapper and process-cached UIA wake-up."""

from __future__ import annotations

import ctypes
import ctypes.wintypes
import json
import os
import queue
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any


_WORKER_SCRIPT_PATH = Path(__file__).resolve().with_name("uia_worker.ps1")


def _collect_visible_child_hwnds(root_hwnd: int, limit: int = 8) -> list[int]:
    if sys.platform != "win32" or not hasattr(ctypes, "windll"):
        return []
    user32 = getattr(ctypes.windll, "user32", None)
    if user32 is None or not hasattr(user32, "EnumChildWindows"):
        return []
    children: list[int] = []
    cb_type = ctypes.WINFUNCTYPE(ctypes.wintypes.BOOL, ctypes.wintypes.HWND, ctypes.wintypes.LPARAM)

    def _cb(child_hwnd, _):
        if child_hwnd and user32.IsWindowVisible(child_hwnd):
            children.append(int(child_hwnd))
        return len(children) < limit

    try:
        user32.EnumChildWindows(ctypes.wintypes.HWND(int(root_hwnd)), cb_type(_cb), 0)
    except Exception:
        return []
    return children


class UIAEnablementCache:
    """Process-cached Chromium/Electron/Vivaldi UIA wake-up tracker."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._by_pid: dict[int, dict[str, Any]] = {}

    def apply_if_needed(self, pid: int, hwnd: int, cua_mod: Any) -> bool:
        if pid <= 0:
            return False
        now = time.monotonic()
        with self._lock:
            st = self._by_pid.get(pid)
            if st is not None:
                if st["ready"]:
                    return False
                if (now - st["applied_at"]) < 0.6:
                    return False
        wake_fn = getattr(cua_mod, "_wake_windows_accessibility", None)
        if callable(wake_fn):
            try:
                wake_fn(int(hwnd), _collect_visible_child_hwnds(hwnd, limit=8))
            except Exception:
                pass
        with self._lock:
            self._by_pid[pid] = {"applied_at": time.monotonic(), "ready": False}
        return True

    def mark_ready(self, pid: int) -> None:
        if pid <= 0:
            return
        with self._lock:
            st = self._by_pid.get(pid)
            if st is not None:
                st["ready"] = True
            else:
                self._by_pid[pid] = {"applied_at": time.monotonic(), "ready": True}

    def reset(self, pid: int | None = None) -> None:
        with self._lock:
            if pid is None:
                self._by_pid.clear()
            else:
                self._by_pid.pop(pid, None)


class PersistentUIAWorker:
    """Persistent single-instance PowerShell UI Automation daemon over stdio JSON lines."""

    def __init__(self, timeout_s: float = 6.0):
        self._timeout_s = timeout_s
        self._lock = threading.Lock()
        self._proc: subprocess.Popen[str] | None = None
        self._line_queue: queue.Queue[str | None] | None = None
        self._reader_thread: threading.Thread | None = None

    @staticmethod
    def is_supported() -> bool:
        if sys.platform != "win32":
            return False
        if os.environ.get("CUA_DISABLE_WINDOWS_UIA") == "1":
            return False
        return _WORKER_SCRIPT_PATH.is_file() and bool(shutil.which("powershell") or shutil.which("pwsh"))

    def _start_locked(self) -> bool:
        if self._proc is not None and self._proc.poll() is None:
            return True
        self._cleanup_proc_locked()
        ps_exe = shutil.which("powershell") or shutil.which("pwsh")
        if not ps_exe or not _WORKER_SCRIPT_PATH.is_file():
            return False
        proc = subprocess.Popen(
            [ps_exe, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", str(_WORKER_SCRIPT_PATH)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
        )
        q_out: queue.Queue[str | None] = queue.Queue()

        def _reader() -> None:
            try:
                assert proc.stdout is not None
                for ln in proc.stdout:
                    q_out.put(ln)
            finally:
                q_out.put(None)

        th = threading.Thread(target=_reader, daemon=True)
        th.start()
        self._proc = proc
        self._line_queue = q_out
        self._reader_thread = th
        return True

    def _cleanup_proc_locked(self) -> None:
        proc = self._proc
        self._proc = None
        self._line_queue = None
        self._reader_thread = None
        if proc is None:
            return
        try:
            if proc.stdin and not proc.stdin.closed:
                if proc.poll() is None:
                    proc.stdin.write('{"op":"quit"}\n')
                    proc.stdin.flush()
                proc.stdin.close()
        except Exception:
            pass
        try:
            proc.wait(timeout=1.5)
        except Exception:
            for fn in (proc.terminate, proc.kill):
                try:
                    fn()
                    proc.wait(timeout=1.0)
                    break
                except Exception:
                    pass
        for stream in (proc.stdout, proc.stderr):
            if stream:
                try:
                    stream.close()
                except Exception:
                    pass

    def request(self, payload: dict[str, Any]) -> dict[str, Any] | None:
        if not self.is_supported():
            return None
        with self._lock:
            for attempt in range(2):
                if not self._start_locked():
                    return None
                proc = self._proc
                q_out = self._line_queue
                if proc is None or q_out is None or proc.stdin is None:
                    return None
                try:
                    proc.stdin.write(json.dumps(payload, separators=(",", ":")) + "\n")
                    proc.stdin.flush()
                    line = q_out.get(timeout=self._timeout_s)
                    if line is None:
                        raise EOFError("UIA worker closed stdout")
                    return json.loads(line.lstrip("\ufeff"))
                except Exception:
                    self._cleanup_proc_locked()
                    if attempt == 1:
                        return None
        return None

    def ping(self) -> bool:
        res = self.request({"op": "ping"})
        return isinstance(res, dict) and bool(res.get("ok"))

    def extract_full(
        self,
        window_id: int,
        bounds: list[int],
        max_nodes: int = 3200,
        max_elements: int = 180,
        freshly_enabled: bool = False,
    ) -> tuple[list[dict[str, Any]], list[dict[str, Any]], bool, bool]:
        rx, ry, rw, rh = [int(v) for v in bounds]
        res = self.request(
            {
                "op": "extract",
                "hwnd": int(window_id),
                "root_x": rx,
                "root_y": ry,
                "root_w": rw,
                "root_h": rh,
                "max_nodes": int(max_nodes),
                "max_elements": int(max_elements),
                "freshly_enabled": bool(freshly_enabled),
            }
        )
        if not isinstance(res, dict) or not res.get("ok"):
            return ([], [], False, False)
        items = res.get("items")
        all_tabs = res.get("all_tabs")
        return (
            items if isinstance(items, list) else [],
            all_tabs if isinstance(all_tabs, list) else [],
            True,
            bool(res.get("has_document", False)),
        )

    def extract_detailed(
        self,
        window_id: int,
        bounds: list[int],
        max_nodes: int = 3200,
        max_elements: int = 180,
        freshly_enabled: bool = False,
    ) -> tuple[list[dict[str, Any]], bool, bool]:
        items, _, ok, has_doc = self.extract_full(
            window_id,
            bounds,
            max_nodes=max_nodes,
            max_elements=max_elements,
            freshly_enabled=freshly_enabled,
        )
        return (items, ok, has_doc)

    def extract(
        self,
        window_id: int,
        bounds: list[int],
        max_nodes: int = 3200,
        max_elements: int = 180,
        freshly_enabled: bool = False,
    ) -> list[dict[str, Any]]:
        items, _, _, _ = self.extract_full(
            window_id,
            bounds,
            max_nodes=max_nodes,
            max_elements=max_elements,
            freshly_enabled=freshly_enabled,
        )
        return items

    def act_detailed(
        self,
        window_id: int,
        eid: str | None = None,
        runtime_id: str | None = None,
        kind: str = "click",
        value: str | None = None,
        action: str = "",
        root_origin: tuple[int, int] = (0, 0),
        is_tab: bool = False,
    ) -> dict[str, Any]:
        res = self.request(
            {
                "op": "act",
                "hwnd": int(window_id),
                "eid": eid or "",
                "runtime_id": runtime_id or "",
                "kind": kind,
                "value": "" if value is None else str(value),
                "action": action,
                "root_x": int(root_origin[0]),
                "root_y": int(root_origin[1]),
                "is_tab": bool(is_tab),
            }
        )
        return res if isinstance(res, dict) else {"ok": False, "tier": "uia_unavailable"}

    def act(
        self,
        window_id: int,
        eid: str | None = None,
        runtime_id: str | None = None,
        kind: str = "click",
        value: str | None = None,
        action: str = "",
    ) -> tuple[bool, str]:
        res = self.act_detailed(window_id, eid=eid, runtime_id=runtime_id, kind=kind, value=value, action=action)
        return (bool(res.get("ok")), str(res.get("tier") or "uia"))

    def scroll(
        self,
        window_id: int,
        bounds: list[int],
        abs_x: float,
        abs_y: float,
        dy_lines: int,
        dx_lines: int,
        eid: str | None = None,
    ) -> tuple[bool, str]:
        rx, ry, rw, rh = [int(v) for v in bounds]
        res = self.request(
            {
                "op": "scroll",
                "hwnd": int(window_id),
                "eid": eid or "",
                "root_x": rx,
                "root_y": ry,
                "root_w": rw,
                "root_h": rh,
                "abs_x": float(abs_x),
                "abs_y": float(abs_y),
                "dy_lines": int(dy_lines),
                "dx_lines": int(dx_lines),
            }
        )
        if isinstance(res, dict):
            return (bool(res.get("ok")), str(res.get("tier") or "uia_scroll"))
        return (False, "uia_unavailable")

    def search_offscreen(
        self,
        window_id: int,
        bounds: list[int],
        query: str,
        role: str | None = None,
        max_matches: int = 8,
    ) -> list[dict[str, Any]]:
        rx, ry, rw, rh = [int(v) for v in bounds]
        res = self.request(
            {
                "op": "search_offscreen",
                "hwnd": int(window_id),
                "root_x": rx,
                "root_y": ry,
                "root_w": rw,
                "root_h": rh,
                "query": str(query or ""),
                "role": str(role or ""),
                "max_matches": int(max_matches),
            }
        )
        if isinstance(res, dict) and res.get("ok") and isinstance(res.get("matches"), list):
            return res["matches"]
        return []

    def scroll_to(
        self,
        window_id: int,
        bounds: list[int],
        query: str,
        role: str | None = None,
        nth: int = 0,
    ) -> dict[str, Any]:
        rx, ry, rw, rh = [int(v) for v in bounds]
        res = self.request(
            {
                "op": "scroll_to",
                "hwnd": int(window_id),
                "root_x": rx,
                "root_y": ry,
                "root_w": rw,
                "root_h": rh,
                "query": str(query or ""),
                "role": str(role or ""),
                "nth": int(nth),
            }
        )
        return res if isinstance(res, dict) else {"ok": False, "tier": "uia_unavailable"}

    def clear(self, window_id: int | None = None) -> None:
        if self._proc is None:
            return
        self.request({"op": "clear", "hwnd": int(window_id) if window_id is not None else None})

    def close(self) -> None:
        with self._lock:
            self._cleanup_proc_locked()
