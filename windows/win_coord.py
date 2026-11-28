#!/usr/bin/env python3
"""In-process and cross-process multi-agent concurrency coordinator for CUA MCP."""

from __future__ import annotations

import ctypes
import ctypes.wintypes
import hashlib
import json
import os
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

if sys.platform != "win32":
    import fcntl


WAIT_OBJECT_0 = 0x00000000
WAIT_ABANDONED = 0x00000080
WAIT_TIMEOUT = 0x00000102
PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
STILL_ACTIVE = 259
ERROR_ACCESS_DENIED = 5

_INPROC_META_LOCK = threading.Lock()
_INPROC_LOCKS: dict[tuple[str, str], threading.Lock] = {}


def _get_inproc_lock(base_dir: str, name: str) -> threading.Lock:
    key = (base_dir, name)
    with _INPROC_META_LOCK:
        lk = _INPROC_LOCKS.get(key)
        if lk is None:
            lk = threading.Lock()
            _INPROC_LOCKS[key] = lk
        return lk


_KERNEL32_LOCK = threading.Lock()
_CACHED_KERNEL32: Any = None


def _is_win32_kernel() -> bool:
    return sys.platform == "win32" and hasattr(ctypes, "windll") and hasattr(ctypes.windll, "kernel32")


def _get_kernel32() -> Any:
    global _CACHED_KERNEL32
    if _CACHED_KERNEL32 is not None:
        return _CACHED_KERNEL32
    with _KERNEL32_LOCK:
        if _CACHED_KERNEL32 is not None:
            return _CACHED_KERNEL32
        k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        k32.OpenProcess.argtypes = [ctypes.wintypes.DWORD, ctypes.wintypes.BOOL, ctypes.wintypes.DWORD]
        k32.OpenProcess.restype = ctypes.wintypes.HANDLE
        k32.GetExitCodeProcess.argtypes = [ctypes.wintypes.HANDLE, ctypes.POINTER(ctypes.wintypes.DWORD)]
        k32.GetExitCodeProcess.restype = ctypes.wintypes.BOOL
        k32.CreateMutexW.argtypes = [ctypes.c_void_p, ctypes.wintypes.BOOL, ctypes.wintypes.LPCWSTR]
        k32.CreateMutexW.restype = ctypes.wintypes.HANDLE
        k32.WaitForSingleObject.argtypes = [ctypes.wintypes.HANDLE, ctypes.wintypes.DWORD]
        k32.WaitForSingleObject.restype = ctypes.wintypes.DWORD
        k32.ReleaseMutex.argtypes = [ctypes.wintypes.HANDLE]
        k32.ReleaseMutex.restype = ctypes.wintypes.BOOL
        k32.CloseHandle.argtypes = [ctypes.wintypes.HANDLE]
        k32.CloseHandle.restype = ctypes.wintypes.BOOL
        _CACHED_KERNEL32 = k32
        return k32


def _is_process_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    if pid == os.getpid():
        return True
    if _is_win32_kernel():
        try:
            kernel32 = _get_kernel32()
            h = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, int(pid))
            if not h:
                return ctypes.get_last_error() == ERROR_ACCESS_DENIED
            try:
                code = ctypes.wintypes.DWORD(0)
                if kernel32.GetExitCodeProcess(h, ctypes.byref(code)):
                    return int(code.value) == STILL_ACTIVE
                return True
            finally:
                kernel32.CloseHandle(h)
        except Exception:
            return True
    try:
        os.kill(int(pid), 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


class LockHandle:
    """Released-once cross-process + in-process exclusive lock handle."""

    def __init__(
        self,
        inproc_lock: threading.Lock,
        *,
        posix_fd: int | None = None,
        win_handle: int | None = None,
        win_kernel32: Any = None,
    ) -> None:
        self._guard = threading.Lock()
        self._released = False
        self._inproc_lock = inproc_lock
        self._posix_fd = posix_fd
        self._win_handle = win_handle
        self._win_kernel32 = win_kernel32

    def unlock(self) -> None:
        with self._guard:
            if self._released:
                return
            self._released = True
            fd = self._posix_fd
            self._posix_fd = None
            wh = self._win_handle
            self._win_handle = None
            k32 = self._win_kernel32
            self._win_kernel32 = None
            inproc = self._inproc_lock

        try:
            if fd is not None:
                try:
                    fcntl.flock(fd, fcntl.LOCK_UN)
                finally:
                    os.close(fd)
            elif wh is not None and k32 is not None:
                try:
                    k32.ReleaseMutex(ctypes.wintypes.HANDLE(wh))
                finally:
                    k32.CloseHandle(ctypes.wintypes.HANDLE(wh))
        finally:
            try:
                inproc.release()
            except RuntimeError:
                pass

    def __enter__(self) -> LockHandle:
        return self

    def __exit__(self, _exc_type: Any, _exc_val: Any, _exc_tb: Any) -> None:
        self.unlock()

    def __del__(self) -> None:
        try:
            self.unlock()
        except Exception:
            pass


class ConcurrencyCoordinator:
    """Strict-hierarchy locks (HID -> PID -> state), shared focus epochs, and window leases."""

    LEASE_TTL_S = 180.0
    ACTIVITY_RETENTION_S = 60.0

    def __init__(self, directory: str | Path | None = None) -> None:
        if directory is not None and str(directory).strip():
            self.base_dir = Path(directory).expanduser().resolve()
        elif os.environ.get("CUA_COORD_DIR", "").strip():
            self.base_dir = Path(os.environ["CUA_COORD_DIR"].strip()).expanduser().resolve()
        else:
            user_tag = str(os.getuid()) if hasattr(os, "getuid") else (os.environ.get("USERNAME") or "user")
            safe_tag = "".join(ch if ch.isalnum() or ch in "-_" else "_" for ch in user_tag) or "user"
            self.base_dir = Path(tempfile.gettempdir()) / f"cua-coord-{safe_tag}"
        self._dir_key = str(self.base_dir)
        self._dir_hash = hashlib.sha256(self._dir_key.encode("utf-8")).hexdigest()[:12]
        self.state_path = self.base_dir / "state.json"
        self._ensure_dir()

    @staticmethod
    def sanitize_agent_id(raw: Any) -> str | None:
        if not isinstance(raw, str):
            return None
        trimmed = raw.strip()
        if not trimmed:
            return None
        out: list[str] = []
        for ch in trimmed:
            if len(out) >= 64:
                break
            code = ord(ch)
            if code < 0x20 or code == 0x7F:
                continue
            if ch in {'"', "'", " ", "\t", "\n", "\r"}:
                out.append("_")
            else:
                out.append(ch)
        clean = "".join(out).strip("_")
        return clean or None

    def _ensure_dir(self) -> None:
        self.base_dir.mkdir(parents=True, exist_ok=True)
        if sys.platform != "win32":
            try:
                os.chmod(self.base_dir, 0o700)
            except OSError:
                pass

    def _acquire_named_lock(self, name: str, timeout_s: float) -> LockHandle | None:
        deadline = time.monotonic() + max(0.05, float(timeout_s))
        inproc = _get_inproc_lock(self._dir_key, name)
        rem = max(0.001, deadline - time.monotonic())
        if not inproc.acquire(timeout=rem):
            return None

        if _is_win32_kernel():
            try:
                k32 = _get_kernel32()
                safe_name = "".join(ch if ch.isalnum() or ch in "-_." else "_" for ch in name)
                mutex_name = f"Local\\Cua_{self._dir_hash}_{safe_name}"
                handle = k32.CreateMutexW(None, False, mutex_name)
                if not handle:
                    inproc.release()
                    return None
                wait_ms = max(1, int(round(max(0.001, deadline - time.monotonic()) * 1000.0)))
                res = int(k32.WaitForSingleObject(handle, wait_ms))
                if res in (WAIT_OBJECT_0, WAIT_ABANDONED):
                    return LockHandle(inproc, win_handle=int(handle), win_kernel32=k32)
                k32.CloseHandle(handle)
                inproc.release()
                return None
            except Exception:
                inproc.release()
                return None

        lock_path = self.base_dir / f"{name}.lock"
        fd = -1
        try:
            try:
                fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
            except FileNotFoundError:
                self._ensure_dir()
                fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
            backoff_s = 0.002
            while True:
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return LockHandle(inproc, posix_fd=fd)
                except BlockingIOError:
                    if time.monotonic() >= deadline:
                        os.close(fd)
                        inproc.release()
                        return None
                    time.sleep(backoff_s)
                    backoff_s = 0.005 if backoff_s < 0.005 else 0.015
        except Exception:
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
            inproc.release()
            return None

    def _read_state_unlocked(self) -> dict[str, Any]:
        default: dict[str, Any] = {"hid_epoch": 0, "pid_epochs": {}, "leases": {}, "activity": {}}
        for _ in range(3):
            try:
                raw_txt = self.state_path.read_text(encoding="utf-8")
                obj = json.loads(raw_txt)
                if isinstance(obj, dict):
                    return {
                        "hid_epoch": int(obj.get("hid_epoch") or 0),
                        "pid_epochs": {str(k): int(v) for k, v in (obj.get("pid_epochs") or {}).items()}
                        if isinstance(obj.get("pid_epochs"), dict)
                        else {},
                        "leases": dict(obj.get("leases")) if isinstance(obj.get("leases"), dict) else {},
                        "activity": dict(obj.get("activity")) if isinstance(obj.get("activity"), dict) else {},
                    }
                return default
            except FileNotFoundError:
                return default
            except (PermissionError, json.JSONDecodeError, OSError):
                time.sleep(0.005)
        return default

    def _write_state_locked(self, st: dict[str, Any]) -> None:
        raw = json.dumps(st, separators=(",", ":"), ensure_ascii=False)
        tmp = self.base_dir / f"state.json.tmp.{os.getpid()}.{threading.get_ident()}"
        try:
            if sys.platform != "win32":
                try:
                    wfd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                except FileNotFoundError:
                    self._ensure_dir()
                    wfd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(wfd, "w", encoding="utf-8") as handle:
                    handle.write(raw)
            else:
                try:
                    tmp.write_text(raw, encoding="utf-8")
                except FileNotFoundError:
                    self._ensure_dir()
                    tmp.write_text(raw, encoding="utf-8")
            for _ in range(5):
                try:
                    os.replace(tmp, self.state_path)
                    return
                except PermissionError:
                    time.sleep(0.005)
        finally:
            if tmp.exists():
                try:
                    tmp.unlink()
                except OSError:
                    pass

    def _reap_stale(self, st: dict[str, Any], now: float) -> None:
        leases = st.get("leases") or {}
        st["leases"] = {
            k: rec
            for k, rec in leases.items()
            if isinstance(rec, dict)
            and rec.get("owner")
            and (now - float(rec.get("updated_at") or 0.0)) <= self.LEASE_TTL_S
            and _is_process_alive(int(rec.get("mcp_pid") or 0))
        }
        activity = st.get("activity") or {}
        st["activity"] = {
            k: rec
            for k, rec in activity.items()
            if isinstance(rec, dict)
            and (now - float(rec.get("updated_at") or 0.0)) <= self.ACTIVITY_RETENTION_S
            and _is_process_alive(int(rec.get("mcp_pid") or 0))
        }
        pid_epochs = st.get("pid_epochs") or {}
        if len(pid_epochs) > 64:
            st["pid_epochs"] = {
                k: v for k, v in pid_epochs.items() if k.isdigit() and _is_process_alive(int(k))
            }

    def _mutate_state(self, fn: Any) -> Any:
        now = time.time()
        guard = self._acquire_named_lock("state", timeout_s=5.0)
        try:
            st = self._read_state_unlocked()
            self._reap_stale(st, now)
            res = fn(st, now)
            self._write_state_locked(st)
            return res
        finally:
            if guard is not None:
                guard.unlock()

    # Strict lock hierarchy: Level 1 (HID) -> Level 2 (PID) -> Level 3 (state)
    def acquire_hid_lock(self, timeout_s: float = 15.0) -> LockHandle | None:
        handle = self._acquire_named_lock("hid", timeout_s=timeout_s)
        if handle is None:
            return None

        def _bump(st: dict[str, Any], _now: float) -> None:
            st["hid_epoch"] = int(st.get("hid_epoch") or 0) + 1

        self._mutate_state(_bump)
        return handle

    def acquire_pid_lock(self, pid: int, timeout_s: float = 15.0) -> LockHandle | None:
        safe_pid = max(0, int(pid or 0))
        handle = self._acquire_named_lock(f"pid-{safe_pid}", timeout_s=timeout_s)
        if handle is None:
            return None

        def _bump(st: dict[str, Any], _now: float) -> None:
            pe = st.setdefault("pid_epochs", {})
            key = str(safe_pid)
            pe[key] = int(pe.get(key) or 0) + 1

        self._mutate_state(_bump)
        return handle

    def current_epochs(self, pid: int = 0) -> tuple[int, int]:
        st = self._read_state_unlocked()
        safe_pid = str(max(0, int(pid or 0)))
        return (int(st.get("hid_epoch") or 0), int((st.get("pid_epochs") or {}).get(safe_pid) or 0))

    def claim_or_refresh_lease(
        self,
        window_id: int,
        app_pid: int,
        agent_id: str | None,
        require_ownership: bool = False,
    ) -> tuple[bool, str | None]:
        wid_key = str(int(window_id))
        my_pid = os.getpid()
        clean_agent = self.sanitize_agent_id(agent_id)

        def _update(st: dict[str, Any], now: float) -> tuple[bool, str | None]:
            existing = (st.get("leases") or {}).get(wid_key)
            if isinstance(existing, dict) and existing.get("owner"):
                owner = str(existing["owner"])
                if clean_agent == owner:
                    st["leases"][wid_key] = {
                        "owner": owner,
                        "app_pid": int(app_pid or 0),
                        "mcp_pid": my_pid,
                        "updated_at": now,
                    }
                    st["activity"][wid_key] = {"mcp_pid": my_pid, "updated_at": now}
                    return (True, None)
                if require_ownership:
                    return (False, owner)
                st["activity"][wid_key] = {"mcp_pid": my_pid, "updated_at": now}
                return (True, owner)
            if clean_agent is not None:
                st["leases"][wid_key] = {
                    "owner": clean_agent,
                    "app_pid": int(app_pid or 0),
                    "mcp_pid": my_pid,
                    "updated_at": now,
                }
            st["activity"][wid_key] = {"mcp_pid": my_pid, "updated_at": now}
            return (True, None)

        return self._mutate_state(_update)

    def release_lease(self, window_id: int) -> None:
        wid_key = str(int(window_id))

        def _rm(st: dict[str, Any], _now: float) -> None:
            st.get("leases", {}).pop(wid_key, None)
            st.get("activity", {}).pop(wid_key, None)

        self._mutate_state(_rm)

    def release_leases_for_agent(self, agent_id: str) -> list[int]:
        clean = self.sanitize_agent_id(agent_id)
        if not clean:
            return []

        def _rm_agent(st: dict[str, Any], _now: float) -> list[int]:
            owned: list[int] = []
            for k, rec in list((st.get("leases") or {}).items()):
                if isinstance(rec, dict) and rec.get("owner") == clean and k.isdigit():
                    owned.append(int(k))
            owned.sort()
            for wid in owned:
                wk = str(wid)
                st.get("leases", {}).pop(wk, None)
                st.get("activity", {}).pop(wk, None)
            return owned

        return self._mutate_state(_rm_agent)

    def clear_all_leases(self) -> None:
        def _clr(st: dict[str, Any], _now: float) -> None:
            st["leases"] = {}
            st["activity"] = {}

        self._mutate_state(_clr)

    def all_lease_owners(self) -> dict[int, str]:
        st = self._read_state_unlocked()
        self._reap_stale(st, time.time())
        out: dict[int, str] = {}
        for k, rec in (st.get("leases") or {}).items():
            if k.isdigit() and isinstance(rec, dict) and rec.get("owner"):
                out[int(k)] = str(rec["owner"])
        return out

    def active_leased_windows(self, app_pid: int, excluding_window_id: int) -> list[int]:
        if int(app_pid or 0) <= 0:
            return []
        st = self._read_state_unlocked()
        self._reap_stale(st, time.time())
        out: list[int] = []
        for k, rec in (st.get("leases") or {}).items():
            if k.isdigit() and isinstance(rec, dict):
                wid = int(k)
                if wid != int(excluding_window_id) and int(rec.get("app_pid") or 0) == int(app_pid):
                    out.append(wid)
        return sorted(out)

    def protected_window_ids(
        self,
        excluding_agent_id: str | None = None,
        recent_activity_s: float = 30.0,
    ) -> set[int]:
        now = time.time()
        my_pid = os.getpid()
        excl = self.sanitize_agent_id(excluding_agent_id)
        st = self._read_state_unlocked()
        self._reap_stale(st, now)
        protected: set[int] = set()
        for k, rec in (st.get("leases") or {}).items():
            if k.isdigit() and isinstance(rec, dict):
                if excl is None or rec.get("owner") != excl:
                    protected.add(int(k))
        for k, rec in (st.get("activity") or {}).items():
            if k.isdigit() and isinstance(rec, dict):
                if int(rec.get("mcp_pid") or 0) != my_pid and (now - float(rec.get("updated_at") or 0.0)) <= recent_activity_s:
                    protected.add(int(k))
        return protected
