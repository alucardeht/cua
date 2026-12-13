#!/usr/bin/env python3
"""Persistent stdio bridge client to the compiled native macOS `cua` MCP binary."""

from __future__ import annotations

import atexit
from contextlib import contextmanager
import json
import os
import re
import select
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any, Callable, Iterator


_NATIVE_MACOS_CUA_BIN_CACHE: dict[tuple[str, str, str, str], str | None] = {}
_NATIVE_MACOS_CUA_CLIENT: NativeMacOSCuaClient | None = None
_NATIVE_MACOS_CUA_CLIENT_LOCK = threading.Lock()
_ACTIVE_AGENT_ID: str | None = None


def set_active_agent_id(agent_id: str | None) -> None:
    global _ACTIVE_AGENT_ID
    clean = str(agent_id).strip() if agent_id is not None else ""
    _ACTIVE_AGENT_ID = clean or None


def get_active_agent_id(explicit: str | None = None) -> str | None:
    if explicit is not None:
        clean = str(explicit).strip()
        if clean:
            return clean
    if _ACTIVE_AGENT_ID:
        return _ACTIVE_AGENT_ID
    env_id = os.environ.get("CUA_AGENT_ID", "").strip()
    return env_id or None


@contextmanager
def scoped_agent_id(agent_id: str | None) -> Iterator[None]:
    if agent_id is None:
        yield
        return
    prev = _ACTIVE_AGENT_ID
    set_active_agent_id(agent_id)
    try:
        yield
    finally:
        set_active_agent_id(prev)


def find_native_macos_cua_bin(platform_fn: Callable[[], str] | None = None) -> str | None:
    plat = platform_fn() if callable(platform_fn) else ("macos" if sys.platform == "darwin" else sys.platform)
    if plat != "macos":
        return None
    if os.environ.get("CUA_DISABLE_DRIVER") == "1" or os.environ.get("CUA_DISABLE_NATIVE_BIN") == "1":
        return None
    override = os.environ.get("CUA_BIN", "").strip()
    cache_key = (
        override,
        os.environ.get("CUA_DISABLE_DRIVER", ""),
        os.environ.get("CUA_DISABLE_NATIVE_BIN", ""),
        os.environ.get("PATH", ""),
    )
    if cache_key in _NATIVE_MACOS_CUA_BIN_CACHE:
        return _NATIVE_MACOS_CUA_BIN_CACHE[cache_key]
    candidates: list[Path] = []
    if override:
        candidates.append(Path(override).expanduser())
    home = Path.home()
    repo_root = Path(__file__).resolve().parents[3]
    candidates.extend(
        [
            home / ".agents" / "bin" / "cua",
            home / ".local" / "bin" / "cua",
            repo_root / "bin" / "cua",
            repo_root / "mcp" / "cua" / "bin" / "cua",
        ]
    )
    which_cua = shutil.which("cua")
    if which_cua:
        candidates.append(Path(which_cua))
    for cand in candidates:
        try:
            if cand.is_file() and os.access(cand, os.X_OK) and cand.name != "cua-driver":
                resolved = str(cand)
                _NATIVE_MACOS_CUA_BIN_CACHE[cache_key] = resolved
                return resolved
        except OSError:
            continue
    _NATIVE_MACOS_CUA_BIN_CACHE[cache_key] = None
    return None


def macos_scroll_delta_to_lines(delta: int) -> int:
    raw = int(delta)
    if raw == 0:
        return 0
    if abs(raw) <= 50:
        return raw
    lines = max(3, min(30, int(round(abs(raw) / 40.0))))
    return lines if raw > 0 else -lines


_STEP_LINE_RE = re.compile(r"^(?:[-*]|\d+[.)])\s")


def format_native_cua_failure(text: str) -> str:
    """Preserve header, failing step line(s), and lease/tab-guard hints from native `cua_act` output."""
    raw_lines = [ln.rstrip() for ln in (text or "").splitlines() if ln.strip()]
    if not raw_lines:
        return "unknown error"
    parts = [raw_lines[0]]
    capture_next_banner = False
    for ln in raw_lines[1:]:
        stripped = ln.strip()
        if stripped.startswith("--- AX") or stripped.startswith("--- OFFSCREEN"):
            break
        if stripped.startswith("--- ") and any(
            tag in stripped for tag in ("WINDOW LEASE CONFLICT", "TAB GUARD", "RENDERER WARNING")
        ):
            parts.append(stripped)
            capture_next_banner = True
            continue
        if capture_next_banner:
            parts.append(stripped)
            capture_next_banner = False
            continue
        low = stripped.lower()
        if _STEP_LINE_RE.match(stripped) and ("ok=false" in low or "tier=" in low):
            if "skipped_after_failure" not in low:
                parts.append(stripped)
    return " | ".join(parts[:6])


class NativeMacOSCuaClient:
    """Single per-process stdio MCP client to the compiled native macOS `cua` binary (`--mcp --cli-bridge`)."""

    def __init__(self, binary_path: str):
        self.binary_path = str(binary_path)
        self._lock = threading.Lock()
        self._proc: subprocess.Popen[bytes] | None = None
        self._req_id = 0
        self._buf = bytearray()
        self._inspected_windows: set[int] = set()

    def has_inspected(self, window_id: int) -> bool:
        return int(window_id) in self._inspected_windows

    def _terminate_locked(self) -> None:
        proc = self._proc
        self._proc = None
        self._buf.clear()
        self._inspected_windows.clear()
        if proc is None:
            return
        try:
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
        except OSError:
            pass
        try:
            proc.wait(timeout=1.5)
        except subprocess.TimeoutExpired:
            try:
                proc.terminate()
                proc.wait(timeout=1.0)
            except (OSError, subprocess.SubprocessError):
                try:
                    proc.kill()
                    proc.wait(timeout=1.0)
                except (OSError, subprocess.SubprocessError):
                    pass
        except (OSError, subprocess.SubprocessError):
            pass
        try:
            if proc.stdout and not proc.stdout.closed:
                proc.stdout.close()
        except OSError:
            pass

    def _readline_timeout_locked(self, timeout: float) -> bytes | None:
        nl = self._buf.find(b"\n")
        if nl >= 0:
            line = bytes(self._buf[:nl])
            del self._buf[: nl + 1]
            return line
        if self._proc is None or self._proc.stdout is None:
            return None
        fd = self._proc.stdout.fileno()
        deadline = time.monotonic() + max(0.05, float(timeout))
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                return None
            try:
                ready, _, _ = select.select([fd], [], [], min(rem, 0.25))
            except (OSError, ValueError):
                return None
            if not ready:
                if self._proc is None or self._proc.poll() is not None:
                    return None
                continue
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                return None
            if not chunk:
                return None
            self._buf.extend(chunk)
            nl = self._buf.find(b"\n")
            if nl >= 0:
                line = bytes(self._buf[:nl])
                del self._buf[: nl + 1]
                return line

    def _rpc_locked(self, method: str, params: dict[str, Any], timeout: float) -> dict[str, Any] | None:
        if self._proc is None or self._proc.stdin is None or self._proc.poll() is not None:
            return None
        self._req_id += 1
        req_id = self._req_id
        payload = (
            json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params}, ensure_ascii=False).encode("utf-8")
            + b"\n"
        )
        try:
            self._proc.stdin.write(payload)
            self._proc.stdin.flush()
        except OSError:
            self._terminate_locked()
            return None
        deadline = time.monotonic() + max(0.2, float(timeout))
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                self._terminate_locked()
                return None
            raw = self._readline_timeout_locked(rem)
            if raw is None:
                self._terminate_locked()
                return None
            text = raw.decode("utf-8", errors="replace").strip()
            if not text:
                continue
            try:
                msg = json.loads(text)
            except json.JSONDecodeError:
                continue
            if isinstance(msg, dict) and msg.get("id") == req_id:
                return msg

    def _ensure_started_locked(self) -> bool:
        if self._proc is not None and self._proc.poll() is None:
            return True
        self._terminate_locked()
        try:
            self._proc = subprocess.Popen(
                [self.binary_path, "--mcp", "--cli-bridge"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                bufsize=0,
            )
        except OSError:
            self._proc = None
            return False
        init_msg = self._rpc_locked(
            "initialize",
            {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": "window-cua", "version": "1.0"},
            },
            timeout=5.0,
        )
        if not isinstance(init_msg, dict) or "result" not in init_msg:
            self._terminate_locked()
            return False
        return True

    def call_tool(self, name: str, arguments: dict[str, Any], timeout: float = 15.0) -> dict[str, Any] | None:
        with self._lock:
            if not self._ensure_started_locked():
                return None
            msg = self._rpc_locked("tools/call", {"name": name, "arguments": arguments}, timeout=timeout)
            if not isinstance(msg, dict):
                return None
            res = msg.get("result")
            return res if isinstance(res, dict) else None

    def inspect_window(self, window_id: int, max_elements: int = 180, agent_id: str | None = None) -> dict[str, Any] | None:
        args: dict[str, Any] = {"window_id": int(window_id), "max_elements": max(20, min(300, int(max_elements)))}
        aid = get_active_agent_id(agent_id)
        if aid:
            args["agent_id"] = aid
        res = self.call_tool("_cli_inspect", args, timeout=12.0)
        if not isinstance(res, dict) or res.get("isError"):
            return None
        content = res.get("content")
        if not isinstance(content, list) or not content:
            return None
        raw_text = content[0].get("text") if isinstance(content[0], dict) else None
        if not isinstance(raw_text, str) or not raw_text.strip():
            return None
        try:
            parsed = json.loads(raw_text)
        except json.JSONDecodeError:
            return None
        if isinstance(parsed, dict) and isinstance(parsed.get("elements"), list):
            self._inspected_windows.add(int(window_id))
            return parsed
        return None

    def act(
        self,
        window_id: int,
        actions: list[dict[str, Any]],
        allow_activate: bool = False,
        timeout: float = 20.0,
        agent_id: str | None = None,
    ) -> dict[str, Any] | None:
        args: dict[str, Any] = {
            "window_id": int(window_id),
            "actions": actions,
            "allow_activate": bool(allow_activate),
            "observe_after": False,
            "image": "never",
            "settle_ms": 0,
            "max_edge": 4096,
        }
        aid = get_active_agent_id(agent_id)
        if aid:
            args["agent_id"] = aid
        res = self.call_tool("cua_act", args, timeout=timeout)
        self._inspected_windows.discard(int(window_id))
        return res

    def close(self) -> None:
        with self._lock:
            self._terminate_locked()


def get_native_macos_cua_client(
    platform_fn: Callable[[], str] | None = None,
    find_bin_fn: Callable[[], str | None] | None = None,
) -> NativeMacOSCuaClient | None:
    global _NATIVE_MACOS_CUA_CLIENT
    binary = find_bin_fn() if callable(find_bin_fn) else find_native_macos_cua_bin(platform_fn=platform_fn)
    if not binary:
        return None
    with _NATIVE_MACOS_CUA_CLIENT_LOCK:
        if _NATIVE_MACOS_CUA_CLIENT is None or _NATIVE_MACOS_CUA_CLIENT.binary_path != binary:
            if _NATIVE_MACOS_CUA_CLIENT is not None:
                _NATIVE_MACOS_CUA_CLIENT.close()
            _NATIVE_MACOS_CUA_CLIENT = NativeMacOSCuaClient(binary)
        return _NATIVE_MACOS_CUA_CLIENT


def close_native_macos_cua_client() -> None:
    global _NATIVE_MACOS_CUA_CLIENT
    with _NATIVE_MACOS_CUA_CLIENT_LOCK:
        client = _NATIVE_MACOS_CUA_CLIENT
        _NATIVE_MACOS_CUA_CLIENT = None
    if client is not None:
        client.close()


atexit.register(close_native_macos_cua_client)
