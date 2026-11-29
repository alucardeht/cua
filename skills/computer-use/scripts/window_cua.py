#!/usr/bin/env python3
import argparse
import ctypes
import ctypes.util
import ctypes.wintypes
import json
import os
import plistlib
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw


MAX_WINDOW_PIXELS = 16_000_000
DEFAULT_VIDEO_FPS = 24
_WIN_CALLBACK = getattr(ctypes, "WINFUNCTYPE", ctypes.CFUNCTYPE)
_RECORDING_TLS = threading.local()
MAX_ACTIONS = 256
MAX_WAIT_MS = 5000
MAX_TEXT_LENGTH = 4096
MAX_ELEMENTS_LIMIT = 500
DEFAULT_MAX_ELEMENTS = 120
PW_RENDERFULLCONTENT = 2
DWMWA_EXTENDED_FRAME_BOUNDS = 9
DWMWA_CLOAKED = 14
GW_OWNER = 4
WM_CLOSE = 0x0010
WM_KEYDOWN = 0x0100
WM_KEYUP = 0x0101
WM_CHAR = 0x0102
WM_SYSKEYDOWN = 0x0104
WM_SYSKEYUP = 0x0105
WM_COMMAND = 0x0111
WM_SETTEXT = 0x000C
WM_GETTEXT = 0x000D
WM_GETTEXTLENGTH = 0x000E
EM_SETSEL = 0x00B1
WM_PASTE = 0x0302
BM_CLICK = 0x00F5
WM_LBUTTONDOWN = 0x0201
WM_LBUTTONUP = 0x0202
WM_LBUTTONDBLCLK = 0x0203
WM_RBUTTONDOWN = 0x0204
WM_RBUTTONUP = 0x0205
WM_MBUTTONDOWN = 0x0207
WM_MBUTTONUP = 0x0208
WM_MOUSEWHEEL = 0x020A
WM_MOUSEMOVE = 0x0200
MK_LBUTTON = 0x0001
MK_RBUTTON = 0x0002
MK_MBUTTON = 0x0010
VK_SHIFT = 0x10
VK_CONTROL = 0x11
VK_MENU = 0x12
VK_LWIN = 0x5B

PROTECTED_WINDOWS_PROCESS_STEMS = {"explorer", "dwm", "csrss", "winlogon", "sihost", "taskhostw", "lsass", "services"}
IGNORED_WINDOW_OWNERS = {"cua-driver", "cuadriver", "cua-driver.exe"}
BROWSER_TAB_ROLES = {"AXRadioButton", "AXTab", "AXTabGroup", "TabItem"}
ALLOWED_AX_ACTIONS = {
    "AXPress",
    "AXShowMenu",
    "AXConfirm",
    "AXCancel",
    "AXIncrement",
    "AXDecrement",
    "AXPick",
    "AXScrollToVisible",
    "AXFocus",
    "AXRaise",
    "performSecondaryAction",
    "selectText",
}
ELEMENT_REF_TOKEN_RE = re.compile(r"^(?!\d+$)[A-Za-z0-9][A-Za-z0-9_.:-]{1,127}$")
ACTION_TYPE_ALIASES = {
    "wait": "wait_ms",
    "sleep": "wait_ms",
    "type_text": "text",
}
ROLE_MATCH_ALIASES = {
    "button": {"axbutton", "button", "axpopupbutton", "axmenubutton", "splitbutton"},
    "input": {"axtextfield", "axtextarea", "axsearchfield", "edit", "axcombobox", "combobox"},
    "textbox": {"axtextfield", "axtextarea", "axsearchfield", "edit"},
    "edit": {"axtextfield", "axtextarea", "axsearchfield", "edit"},
    "link": {"axlink", "hyperlink"},
    "checkbox": {"axcheckbox", "checkbox"},
    "radio": {"axradiobutton", "radiobutton"},
    "combobox": {"axpopupbutton", "axcombobox", "combobox"},
    "dropdown": {"axpopupbutton", "axcombobox", "combobox"},
    "select": {"axpopupbutton", "axcombobox", "combobox"},
    "menuitem": {"axmenuitem", "menuitem"},
    "tab": {"axtab", "tabitem"},
    "text": {"axstatictext", "axheading", "text"},
}
VALIDATION_ARTIFACT_SUFFIXES = {
    ".mp4",
    ".webm",
    ".mov",
    ".gif",
    ".png",
    ".jpg",
    ".jpeg",
    ".webp",
    ".bmp",
    ".json",
}

NAMED_KEY_CODES_WINDOWS = {
    "return": 0x0D,
    "enter": 0x0D,
    "escape": 0x1B,
    "esc": 0x1B,
    "tab": 0x09,
    "space": 0x20,
    "backspace": 0x08,
    "back": 0x08,
    "bksp": 0x08,
    "delete": 0x2E,
    "del": 0x2E,
    "forwarddelete": 0x2E,
    "insert": 0x2D,
    "ins": 0x2D,
    "up": 0x26,
    "arrowup": 0x26,
    "down": 0x28,
    "arrowdown": 0x28,
    "left": 0x25,
    "arrowleft": 0x25,
    "right": 0x27,
    "arrowright": 0x27,
    "home": 0x24,
    "end": 0x23,
    "pageup": 0x21,
    "pgup": 0x21,
    "prior": 0x21,
    "pagedown": 0x22,
    "pgdn": 0x22,
    "next": 0x22,
    "apps": 0x5D,
    "contextmenu": 0x5D,
    "win": 0x5B,
    "meta": 0x5B,
    "capslock": 0x14,
    "printscreen": 0x2C,
    "pause": 0x13,
    "minus": 0xBD,
    "-": 0xBD,
    "equal": 0xBB,
    "equals": 0xBB,
    "=": 0xBB,
    "plus": 0xBB,
    "comma": 0xBC,
    ",": 0xBC,
    "period": 0xBE,
    ".": 0xBE,
    "slash": 0xBF,
    "/": 0xBF,
    "semicolon": 0xBA,
    ";": 0xBA,
    "quote": 0xDE,
    "'": 0xDE,
    "backslash": 0xDC,
    "\\": 0xDC,
    "lbracket": 0xDB,
    "[": 0xDB,
    "rbracket": 0xDD,
    "]": 0xDD,
    "grave": 0xC0,
    "`": 0xC0,
    **{f"f{i}": 0x6F + i for i in range(1, 13)},
}

NAMED_KEY_CODES_MACOS = {
    "return": 36,
    "enter": 76,
    "escape": 53,
    "esc": 53,
    "tab": 48,
    "space": 49,
    "backspace": 51,
    "bksp": 51,
    "delete": 117,
    "del": 117,
    "up": 126,
    "down": 125,
    "left": 123,
    "right": 124,
    "home": 115,
    "end": 119,
    "pageup": 116,
    "pgup": 116,
    "pagedown": 121,
    "pgdn": 121,
    "f1": 122,
    "f2": 120,
    "f3": 99,
    "f4": 118,
    "f5": 96,
    "f6": 97,
    "f7": 98,
    "f8": 100,
    "f9": 101,
    "f10": 109,
    "f11": 103,
    "f12": 111,
    "a": 0,
    "s": 1,
    "d": 2,
    "f": 3,
    "h": 4,
    "g": 5,
    "z": 6,
    "x": 7,
    "c": 8,
    "v": 9,
    "b": 11,
    "q": 12,
    "w": 13,
    "e": 14,
    "r": 15,
    "y": 16,
    "t": 17,
    "1": 18,
    "2": 19,
    "3": 20,
    "4": 21,
    "6": 22,
    "5": 23,
    "equals": 24,
    "=": 24,
    "9": 25,
    "7": 26,
    "minus": 27,
    "-": 27,
    "8": 28,
    "0": 29,
    "rbracket": 30,
    "]": 30,
    "o": 31,
    "u": 32,
    "lbracket": 33,
    "[": 33,
    "i": 34,
    "p": 35,
    "l": 37,
    "j": 38,
    "quote": 39,
    "'": 39,
    "k": 40,
    "semicolon": 41,
    ";": 41,
    "backslash": 42,
    "\\": 42,
    "comma": 43,
    ",": 43,
    "slash": 44,
    "/": 44,
    "n": 45,
    "m": 46,
    "period": 47,
    ".": 47,
    "grave": 50,
    "`": 50,
}


class RECT(ctypes.Structure):
    _fields_ = [("left", ctypes.c_long), ("top", ctypes.c_long), ("right", ctypes.c_long), ("bottom", ctypes.c_long)]


class POINT(ctypes.Structure):
    _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]


class LASTINPUTINFO(ctypes.Structure):
    _fields_ = [("cbSize", ctypes.c_uint), ("dwTime", ctypes.c_uint)]


class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [
        ("biSize", ctypes.c_uint32),
        ("biWidth", ctypes.c_int32),
        ("biHeight", ctypes.c_int32),
        ("biPlanes", ctypes.c_uint16),
        ("biBitCount", ctypes.c_uint16),
        ("biCompression", ctypes.c_uint32),
        ("biSizeImage", ctypes.c_uint32),
        ("biXPelsPerMeter", ctypes.c_int32),
        ("biYPelsPerMeter", ctypes.c_int32),
        ("biClrUsed", ctypes.c_uint32),
        ("biClrImportant", ctypes.c_uint32),
    ]


class STARTUPINFOW(ctypes.Structure):
    _fields_ = [
        ("cb", ctypes.wintypes.DWORD),
        ("lpReserved", ctypes.wintypes.LPWSTR),
        ("lpDesktop", ctypes.wintypes.LPWSTR),
        ("lpTitle", ctypes.wintypes.LPWSTR),
        ("dwX", ctypes.wintypes.DWORD),
        ("dwY", ctypes.wintypes.DWORD),
        ("dwXSize", ctypes.wintypes.DWORD),
        ("dwYSize", ctypes.wintypes.DWORD),
        ("dwXCountChars", ctypes.wintypes.DWORD),
        ("dwYCountChars", ctypes.wintypes.DWORD),
        ("dwFillAttribute", ctypes.wintypes.DWORD),
        ("dwFlags", ctypes.wintypes.DWORD),
        ("wShowWindow", ctypes.wintypes.WORD),
        ("cbReserved2", ctypes.wintypes.WORD),
        ("lpReserved2", ctypes.c_void_p),
        ("hStdInput", ctypes.wintypes.HANDLE),
        ("hStdOutput", ctypes.wintypes.HANDLE),
        ("hStdError", ctypes.wintypes.HANDLE),
    ]


class PROCESS_INFORMATION(ctypes.Structure):
    _fields_ = [
        ("hProcess", ctypes.wintypes.HANDLE),
        ("hThread", ctypes.wintypes.HANDLE),
        ("dwProcessId", ctypes.wintypes.DWORD),
        ("dwThreadId", ctypes.wintypes.DWORD),
    ]


class _CGPoint(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


class _CGSize(ctypes.Structure):
    _fields_ = [("width", ctypes.c_double), ("height", ctypes.c_double)]


def current_platform():
    if os.name == "nt":
        return "windows"
    if sys.platform == "darwin":
        return "macos"
    return "linux"


def snapshot_cache_dir() -> Path:
    uid = os.getuid() if hasattr(os, "getuid") else "user"
    directory = Path(tempfile.gettempdir()) / f"cua-snapshots-{uid}"
    directory.mkdir(parents=True, exist_ok=True)
    if os.name != "nt":
        try:
            os.chmod(directory, 0o700)
        except OSError:
            pass
    return directory


def snapshot_path_for_window(window_id: int, cache_dir: Path = None) -> Path:
    base = cache_dir if cache_dir is not None else snapshot_cache_dir()
    base.mkdir(parents=True, exist_ok=True)
    return base / f"window-{int(window_id)}.json"


def load_window_snapshot(window_id: int, cache_dir: Path = None):
    path = snapshot_path_for_window(window_id, cache_dir)
    if not path.is_file() or path.is_symlink():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, json.JSONDecodeError):
        return None


def save_window_snapshot(window_id: int, snapshot: dict, cache_dir: Path = None) -> Path:
    path = snapshot_path_for_window(window_id, cache_dir)
    if path.is_symlink():
        raise ValueError("Refusing to write snapshot through symlink")
    payload = json.dumps(snapshot, ensure_ascii=False)
    path.write_text(payload, encoding="utf-8")
    if os.name != "nt":
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
    return path


def find_media_tool(name: str):
    found = shutil.which(name)
    if found or os.name != "nt":
        return found
    local_app = os.environ.get("LOCALAPPDATA", "")
    if not local_app:
        return None
    extra_dirs = []
    links_dir = Path(local_app) / "Microsoft" / "WinGet" / "Links"
    if links_dir.is_dir():
        extra_dirs.append(str(links_dir))
    pkgs_root = Path(local_app) / "Microsoft" / "WinGet" / "Packages"
    if pkgs_root.is_dir():
        for pkg in sorted(pkgs_root.glob("*FFmpeg*"), reverse=True):
            for cand in (pkg / "bin", *sorted(pkg.glob("*/bin"), reverse=True)):
                if cand.is_dir():
                    extra_dirs.append(str(cand))
    if not extra_dirs:
        return None
    merged_path = os.pathsep.join([p for p in [os.environ.get("PATH", ""), *extra_dirs] if p])
    return shutil.which(name, path=merged_path)


_CUA_DRIVER_CACHE: dict[tuple[str, str, str], str | None] = {}


def _find_cua_driver():
    if os.environ.get("CUA_DISABLE_DRIVER") == "1":
        return None
    override = os.environ.get("CUA_DRIVER_CMD", "").strip()
    cache_key = (override, os.environ.get("PATH", ""), os.environ.get("LOCALAPPDATA", ""))
    if cache_key in _CUA_DRIVER_CACHE:
        return _CUA_DRIVER_CACHE[cache_key]
    if override:
        p = Path(override).expanduser()
        if p.is_file() and os.access(p, os.X_OK):
            _CUA_DRIVER_CACHE[cache_key] = str(p)
            return str(p)
    found = shutil.which("cua-driver")
    if found:
        _CUA_DRIVER_CACHE[cache_key] = found
        return found
    home = Path.home()
    candidates = [
        home / ".local" / "bin" / ("cua-driver.exe" if os.name == "nt" else "cua-driver"),
        Path("/Applications/CuaDriver.app/Contents/MacOS/cua-driver"),
    ]
    if os.name == "nt":
        local_app = os.environ.get("LOCALAPPDATA", "")
        if local_app:
            candidates.append(Path(local_app) / "cua-driver" / "cua-driver.exe")
            candidates.append(Path(local_app) / "Programs" / "cua-driver" / "cua-driver.exe")
    hermes_tools = home / ".hermes" / "tools"
    if hermes_tools.is_dir():
        for d in sorted(hermes_tools.glob("cua-driver-*"), reverse=True):
            candidates.append(d / ("cua-driver.exe" if os.name == "nt" else "cua-driver"))
    for cand in candidates:
        try:
            if cand.is_file() and os.access(cand, os.X_OK):
                _CUA_DRIVER_CACHE[cache_key] = str(cand)
                return str(cand)
        except OSError:
            continue
    _CUA_DRIVER_CACHE[cache_key] = None
    return None


def _cua_socket_path(cache_dir: Path = None) -> Path:
    base = cache_dir if cache_dir is not None else snapshot_cache_dir()
    base.mkdir(parents=True, exist_ok=True)
    return base / "cua-daemon.sock"


def _is_unix_socket_alive(sock_path: Path) -> bool:
    if os.name == "nt" or not sock_path.exists() or sock_path.is_symlink():
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(0.35)
    try:
        s.connect(str(sock_path))
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except OSError:
            pass


SESSION_TOOLS = {"get_window_state", "click", "type_text", "set_value", "move_cursor", "press_key", "hotkey", "scroll"}


def _cua_call(tool_name: str, args_dict: dict, use_daemon: bool = True, cache_dir: Path = None, timeout: float = 8.0):
    binary = _find_cua_driver()
    if not binary:
        return None
    env = {**os.environ, "CUA_DRIVER_RS_TELEMETRY_ENABLED": "0"}
    sock_path = _cua_socket_path(cache_dir)
    if use_daemon and os.name != "nt":
        _ensure_cua_daemon(cache_dir=cache_dir)
    payload = dict(args_dict) if isinstance(args_dict, dict) else {}
    if tool_name in SESSION_TOOLS and "session" not in payload:
        payload["session"] = "window-cua"
    has_sock = os.name != "nt" and _is_unix_socket_alive(sock_path)
    cmd = [binary, "call", tool_name, json.dumps(payload, ensure_ascii=False)]
    if has_sock:
        cmd.extend(["--socket", str(sock_path)])
    else:
        cmd.append("--no-permissions-gate")
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
        if res.returncode != 0 and has_sock and tool_name != "start_session" and "start_session" in ((res.stdout or "") + (res.stderr or "")):
            subprocess.run(
                [binary, "call", "start_session", json.dumps({"session": payload.get("session", "window-cua")}), "--socket", str(sock_path)],
                capture_output=True,
                text=True,
                timeout=2.0,
                env=env,
            )
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
        if res.returncode != 0 or not res.stdout.strip():
            return None
        parsed = json.loads(res.stdout.strip())
        if not isinstance(parsed, dict):
            return None
        if parsed.get("ok") is False or parsed.get("isError") is True or parsed.get("status") == "refused":
            return None
        if "result" in parsed and isinstance(parsed["result"], dict):
            result = parsed["result"]
            if result.get("isError") or result.get("status") == "refused":
                return None
            return result
        return parsed
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        return None


def _ensure_cua_daemon(cache_dir: Path = None) -> bool:
    if os.name == "nt":
        return False
    binary = _find_cua_driver()
    if not binary:
        return False
    sock_path = _cua_socket_path(cache_dir)
    if _is_unix_socket_alive(sock_path):
        return True
    try:
        if sock_path.exists() and not sock_path.is_symlink():
            sock_path.unlink(missing_ok=True)
    except OSError:
        pass
    env = {**os.environ, "CUA_DRIVER_RS_TELEMETRY_ENABLED": "0"}
    try:
        subprocess.run(
            [
                sys.executable,
                "-S",
                "-c",
                "import subprocess, sys; subprocess.Popen(sys.argv[1:], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)",
                binary,
                "serve",
                "--embedded",
                "--socket",
                str(sock_path),
                "--no-permissions-gate",
                "--dangerously-bypass-approvals",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            stdin=subprocess.DEVNULL,
            timeout=3.0,
            env=env,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline:
        if _is_unix_socket_alive(sock_path):
            _cua_call("start_session", {"session": "window-cua"}, use_daemon=False, cache_dir=cache_dir, timeout=2.0)
            return True
        time.sleep(0.05)
    return False


def _window_origin(window_id: int) -> tuple:
    try:
        for candidate in _fast_window_metadata_list():
            if int(candidate.get("window_id", 0)) == int(window_id):
                b = candidate.get("bounds", [0, 0, 0, 0])
                return (int(b[0]), int(b[1]))
    except Exception:
        pass
    return (0, 0)


def _move_virtual_cursor(window_id: int, pid: int, rel_x: int, rel_y: int, cache_dir: Path = None) -> bool:
    if not _find_cua_driver():
        return False
    win_x, win_y = _window_origin(window_id)
    target = {"kind": "window", "window_id": int(window_id)}
    if pid and int(pid) > 0:
        target["pid"] = int(pid)
    res = _cua_call(
        "move_cursor",
        {
            "scope": "window",
            "x": float(win_x + int(rel_x)),
            "y": float(win_y + int(rel_y)),
            "target": target,
        },
        use_daemon=(os.name != "nt"),
        cache_dir=cache_dir,
        timeout=3.0,
    )
    return res is not None


def _is_ignored_window_owner(owner_or_title: str) -> bool:
    cleaned = str(owner_or_title or "").strip().lower()
    if not cleaned:
        return False
    if cleaned in IGNORED_WINDOW_OWNERS or cleaned in {"cua", "__cua_overlay__"}:
        return True
    for prefix in IGNORED_WINDOW_OWNERS:
        if cleaned.startswith(f"{prefix} - "):
            return True
    return False


def element_signature(elem: dict) -> tuple:
    return (
        str(elem.get("role", "")),
        str(elem.get("label", "")),
        str(elem.get("value", "")),
        tuple(elem.get("bounds", [0, 0, 0, 0])),
        bool(elem.get("enabled", True)),
    )


def compute_element_diff(previous_elements, current_elements) -> dict:
    if previous_elements is None:
        return {
            "has_previous": False,
            "added": list(current_elements),
            "changed": [],
            "removed": [],
            "unchanged_count": 0,
        }
    prev_by_key = {}
    prev_counts = {}
    for item in previous_elements:
        base = (str(item.get("role", "")), str(item.get("label", "")), tuple(item.get("bounds", [0, 0, 0, 0])[:2]))
        occ = prev_counts.get(base, 0)
        prev_counts[base] = occ + 1
        prev_by_key[(*base, occ)] = item

    added = []
    changed = []
    unchanged_count = 0
    seen_keys = set()
    curr_counts = {}

    for item in current_elements:
        base = (str(item.get("role", "")), str(item.get("label", "")), tuple(item.get("bounds", [0, 0, 0, 0])[:2]))
        occ = curr_counts.get(base, 0)
        curr_counts[base] = occ + 1
        key = (*base, occ)
        seen_keys.add(key)
        prev = prev_by_key.get(key)
        if prev is None:
            added.append(item)
        elif element_signature(prev) != element_signature(item):
            changed.append(item)
        else:
            unchanged_count += 1

    removed = [
        prev
        for key, prev in prev_by_key.items()
        if key not in seen_keys
    ]
    return {
        "has_previous": True,
        "added": added,
        "changed": changed,
        "removed": removed,
        "unchanged_count": unchanged_count,
    }


def render_som_overlay(image_path: Path, elements: list, scale: tuple = (1.0, 1.0)) -> None:
    sx, sy = float(scale[0]), float(scale[1])
    with Image.open(image_path) as raw:
        canvas = raw.convert("RGBA")
    draw = ImageDraw.Draw(canvas)
    width, height = canvas.size
    stroke = max(2, int(round(2 * max(sx, sy))))
    badge_h = max(14, int(round(14 * sy)))
    for elem in elements:
        idx = elem.get("index")
        bounds = elem.get("bounds")
        if not idx or not isinstance(bounds, list) or len(bounds) != 4:
            continue
        x, y, w, h = [int(v) for v in bounds]
        x1 = max(0, min(width - 1, int(round(x * sx))))
        y1 = max(0, min(height - 1, int(round(y * sy))))
        x2 = max(x1 + 1, min(width, int(round((x + max(1, w)) * sx))))
        y2 = max(y1 + 1, min(height, int(round((y + max(1, h)) * sy))))
        draw.rectangle([x1, y1, x2, y2], outline=(255, 59, 48, 235), width=stroke)
        tag = str(idx)
        badge_w = max(16, 7 * len(tag) + 6)
        bx1 = x1
        by1 = max(0, y1 - badge_h if y1 >= badge_h else y1)
        bx2 = min(width, bx1 + badge_w)
        by2 = min(height, by1 + badge_h)
        draw.rectangle([bx1, by1, bx2, by2], fill=(255, 59, 48, 245))
        draw.text((bx1 + 3, by1 + 1), tag, fill=(255, 255, 255, 255))
    canvas.save(image_path, format="PNG")


def render_coordinate_grid_overlay(image_path: Path, step: int = 100, scale: tuple = (1.0, 1.0)) -> None:
    step = max(40, int(step))
    half = max(20, step // 2)
    sx, sy = float(scale[0]), float(scale[1])
    with Image.open(image_path) as raw:
        base = raw.convert("RGBA")
    width, height = base.size
    log_w = max(1, int(round(width / max(0.25, sx))))
    log_h = max(1, int(round(height / max(0.25, sy))))
    overlay = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    draw = ImageDraw.Draw(overlay)
    for lx in range(half, log_w, half):
        px = min(width - 1, int(round(lx * sx)))
        is_major = (lx % step) == 0
        draw.line([(px, 0), (px, height - 1)], fill=(0, 210, 255, 110 if is_major else 42), width=1)
        if is_major:
            tag = str(lx)
            tw = 6 * len(tag) + 6
            bx = max(0, min(width - tw, px - tw // 2))
            draw.rectangle([bx, 2, bx + tw, 15], fill=(15, 23, 42, 215))
            draw.text((bx + 3, 3), tag, fill=(0, 230, 255, 255))
    for ly in range(half, log_h, half):
        py = min(height - 1, int(round(ly * sy)))
        is_major = (ly % step) == 0
        draw.line([(0, py), (width - 1, py)], fill=(0, 210, 255, 110 if is_major else 42), width=1)
        if is_major:
            tag = str(ly)
            tw = 6 * len(tag) + 6
            by = max(0, min(height - 14, py - 7))
            draw.rectangle([2, by, 2 + tw, by + 13], fill=(15, 23, 42, 215))
            draw.text((5, by + 1), tag, fill=(0, 230, 255, 255))
    for ly in range(step * 2, log_h - 24, step * 2):
        py = int(round(ly * sy))
        for lx in range(step * 2, log_w - 48, step * 2):
            px = int(round(lx * sx))
            tag = f"{lx},{ly}"
            tw = 6 * len(tag) + 6
            draw.rectangle([px + 2, py + 2, px + 2 + tw, py + 15], fill=(15, 23, 42, 185))
            draw.text((px + 5, py + 3), tag, fill=(255, 230, 128, 245))
    combined = Image.alpha_composite(base, overlay)
    combined.save(image_path, format="PNG")



def _draw_cursor_on_image(canvas: Image.Image, x: int, y: int, label: str = "AGENT", clicked: bool = False, scale: tuple = (1.0, 1.0)) -> Image.Image:
    sx, sy = float(scale[0]), float(scale[1])
    out = canvas.copy() if canvas.mode == "RGBA" else canvas.convert("RGBA")
    draw = ImageDraw.Draw(out)
    width, height = out.size
    cx = max(0, min(width - 1, int(round(int(x) * sx))))
    cy = max(0, min(height - 1, int(round(int(y) * sy))))
    if clicked:
        r_outer = 18
        draw.ellipse([cx - r_outer, cy - r_outer, cx + r_outer, cy + r_outer], outline=(255, 149, 0, 235), width=3)
    r = 10
    draw.ellipse([cx - r, cy - r, cx + r, cy + r], outline=(0, 210, 255, 250), width=3)
    pointer = [
        (cx, cy),
        (min(width - 1, cx + 14), min(height - 1, cy + 6)),
        (min(width - 1, cx + 8), min(height - 1, cy + 8)),
        (min(width - 1, cx + 6), min(height - 1, cy + 14)),
    ]
    draw.polygon(pointer, fill=(255, 149, 0, 245) if clicked else (0, 210, 255, 240), outline=(15, 23, 42, 255))
    draw.ellipse([cx - 3, cy - 3, cx + 3, cy + 3], fill=(255, 59, 48, 255))
    if label:
        tag = str(label)[:24]
        tw = max(24, 6 * len(tag) + 8)
        bx1 = min(max(0, cx + 12), max(0, width - tw))
        by1 = min(max(0, cy + 12), max(0, height - 16))
        draw.rectangle([bx1, by1, min(width, bx1 + tw), min(height, by1 + 14)], fill=(0, 122, 255, 240))
        draw.text((bx1 + 4, by1 + 2), tag, fill=(255, 255, 255, 255))
    return out


def render_cursor_overlay(image_path: Path, x: int, y: int, label: str = "AGENT", scale: tuple = (1.0, 1.0)) -> None:
    with Image.open(image_path) as raw:
        canvas = _draw_cursor_on_image(raw, x, y, label=label, scale=scale)
    canvas.save(image_path, format="PNG")


def _compute_frame_and_roi_diff_pct(before_img: Image.Image, after_img: Image.Image, roi_box: tuple = None) -> tuple:
    if before_img is None or after_img is None or before_img.size != after_img.size:
        return (100.0, 100.0)
    w, h = before_img.size
    if w <= 0 or h <= 0:
        return (0.0, 0.0)
    b_rgb = before_img if before_img.mode == "RGB" else before_img.convert("RGB")
    a_rgb = after_img if after_img.mode == "RGB" else after_img.convert("RGB")
    diff_gray = ImageChops.difference(b_rgb, a_rgb).convert("L")
    frame_changed = sum(diff_gray.histogram()[11:]) / float(w * h) * 100.0
    if roi_box is None:
        return (round(frame_changed, 3), round(frame_changed, 3))
    rx1, ry1, rx2, ry2 = [int(v) for v in roi_box]
    x1 = max(0, min(w - 1, rx1))
    y1 = max(0, min(h - 1, ry1))
    x2 = max(x1 + 1, min(w, rx2))
    y2 = max(y1 + 1, min(h, ry2))
    roi_area = max(1, (x2 - x1) * (y2 - y1))
    roi_changed = sum(diff_gray.crop((x1, y1, x2, y2)).histogram()[11:]) / float(roi_area) * 100.0
    return (round(frame_changed, 3), round(roi_changed, 3))


def render_contact_sheet(
    frames_with_labels: list,
    output_path: Path,
    columns: int = None,
    tile_size: tuple = (640, 360),
    overwrite: bool = False,
) -> dict:
    if not frames_with_labels:
        raise ValueError("Cannot render contact sheet from empty frame list")
    destination = prepare_output_file(output_path, overwrite=overwrite)
    tw, th = int(tile_size[0]), int(tile_size[1])
    count = len(frames_with_labels)
    cols = int(columns) if columns and columns > 0 else min(3 if count > 4 else 2, max(1, count))
    rows = (count + cols - 1) // cols
    pad = 12
    header_h = 34
    label_h = 26
    cell_w = tw + pad * 2
    cell_h = th + label_h + pad
    sheet_w = cols * cell_w
    sheet_h = header_h + rows * cell_h + pad
    sheet = Image.new("RGB", (sheet_w, sheet_h), (23, 28, 36))
    draw = ImageDraw.Draw(sheet)
    draw.text((pad, 10), f"CONTACT SHEET ({count} FRAMES) | INSPECT THIS SHEET FIRST BEFORE OPENING INDIVIDUAL FRAMES", fill=(255, 255, 255))
    for idx, item in enumerate(frames_with_labels):
        img = item[0] if isinstance(item, tuple) else item["image"]
        caption = str(item[1] if isinstance(item, tuple) else item.get("label", f"Step {idx + 1:02d}")).strip()
        col = idx % cols
        row = idx // cols
        x0 = col * cell_w + pad
        y0 = header_h + row * cell_h
        preview = img.convert("RGBA")
        preview.thumbnail((tw, th), Image.Resampling.LANCZOS)
        px = x0 + (tw - preview.width) // 2
        py = y0 + (th - preview.height) // 2
        sheet.paste(preview, (px, py), preview)
        draw.rectangle([x0, y0, x0 + tw - 1, y0 + th - 1], outline=(64, 78, 98), width=1)
        if re.match(r"^(\d{2}\b|step\s+\d+\b)", caption, re.IGNORECASE):
            label_text = caption[:78]
        else:
            label_text = f"{idx + 1:02d}  {caption[:72]}"
        draw.text((x0 + 4, y0 + th + 5), label_text, fill=(235, 240, 248))
    with destination.open("wb" if overwrite else "xb") as handle:
        sheet.save(handle, format="PNG")
    return {"output": str(destination), "frames": count, "size": [sheet_w, sheet_h]}


def _spawn_windows_desktop_process(cmd_line_or_args, cwd: str = None, show_window: int = 1) -> int:
    attach_interactive_desktop()
    if isinstance(cmd_line_or_args, (list, tuple)):
        cmd_line = subprocess.list2cmdline([str(x) for x in cmd_line_or_args])
    else:
        cmd_line = str(cmd_line_or_args)
    kernel32 = ctypes.windll.kernel32
    si = STARTUPINFOW()
    si.cb = ctypes.sizeof(STARTUPINFOW)
    si.lpDesktop = "Winsta0\\Default"
    si.dwFlags = 1  # STARTF_USESHOWWINDOW
    si.wShowWindow = int(show_window)
    pi = PROCESS_INFORMATION()
    cmd_buf = ctypes.create_unicode_buffer(cmd_line)
    cwd_str = str(cwd) if cwd else None
    ok = kernel32.CreateProcessW(
        None,
        cmd_buf,
        None,
        None,
        False,
        0,
        None,
        cwd_str,
        ctypes.byref(si),
        ctypes.byref(pi),
    )
    if not ok:
        err = int(kernel32.GetLastError())
        raise ValueError(f"CreateProcessW on Winsta0\\Default failed (error {err}) for: {cmd_line}")
    pid = int(pi.dwProcessId)
    if pi.hThread:
        kernel32.CloseHandle(pi.hThread)
    if pi.hProcess:
        kernel32.CloseHandle(pi.hProcess)
    return pid


_WINDOWS_DPI_INITIALIZED = False


def enable_windows_dpi_awareness() -> bool:
    global _WINDOWS_DPI_INITIALIZED
    if current_platform() != "windows":
        return False
    if _WINDOWS_DPI_INITIALIZED:
        return True
    _WINDOWS_DPI_INITIALIZED = True
    try:
        user32 = ctypes.windll.user32
        if hasattr(user32, "SetProcessDpiAwarenessContext"):
            if user32.SetProcessDpiAwarenessContext(ctypes.c_ssize_t(-4)):
                return True
        shcore = getattr(ctypes.windll, "shcore", None)
        if shcore is not None and hasattr(shcore, "SetProcessDpiAwareness"):
            if shcore.SetProcessDpiAwareness(2) == 0:
                return True
        if hasattr(user32, "SetProcessDPIAware"):
            if user32.SetProcessDPIAware():
                return True
    except Exception:
        pass
    return False


def attach_interactive_desktop():
    if current_platform() != "windows" or not hasattr(ctypes, "windll"):
        return
    if not isinstance(getattr(ctypes.windll, "user32", None), getattr(ctypes, "WinDLL", object)):
        return
    enable_windows_dpi_awareness()
    if current_desktop_name().lower() == "default":
        return
    user32 = ctypes.windll.user32
    user32.OpenDesktopW.argtypes = [ctypes.wintypes.LPCWSTR, ctypes.wintypes.DWORD, ctypes.wintypes.BOOL, ctypes.wintypes.DWORD]
    user32.OpenDesktopW.restype = ctypes.wintypes.HANDLE
    hdesk = user32.OpenDesktopW("Default", 0, False, 0x01FF)
    if hdesk:
        user32.SetThreadDesktop(hdesk)


def current_desktop_name():
    if current_platform() != "windows" or not hasattr(ctypes, "windll"):
        return "default"
    user32 = ctypes.windll.user32
    kernel32 = ctypes.windll.kernel32
    hdesk = user32.GetThreadDesktop(kernel32.GetCurrentThreadId())
    if not hdesk:
        return "unknown"
    buf = ctypes.create_unicode_buffer(256)
    if not user32.GetUserObjectInformationW(hdesk, 2, buf, ctypes.sizeof(buf), None):
        return "unknown"
    return buf.value or "unknown"


def pack_lparam(x, y):
    return ((int(y) & 0xFFFF) << 16) | (int(x) & 0xFFFF)


def _validate_positive_element(value, label="element"):
    return _validate_element_ref(value, label=label)


def _validate_element_ref(value, label="element"):
    if type(value) is int:
        if 1 <= value <= MAX_ELEMENTS_LIMIT:
            return value
        raise ValueError(f"{label} requires a 1-based integer index between 1 and {MAX_ELEMENTS_LIMIT}")
    if isinstance(value, str):
        cleaned = value.strip()
        if ELEMENT_REF_TOKEN_RE.match(cleaned):
            return cleaned
    raise ValueError(f"{label} requires a 1-based integer index between 1 and {MAX_ELEMENTS_LIMIT} or a valid element_token")


def _unwrap_actions_payload(data):
    if isinstance(data, dict):
        if isinstance(data.get("actions"), list):
            return data["actions"]
        if isinstance(data.get("steps"), list):
            return data["steps"]
        if "type" in data or "action" in data:
            return [data]
    return data


def _normalize_action_item(raw_item):
    if not isinstance(raw_item, dict):
        raise ValueError('Each action must be an object with a string type, e.g. {"type": "click", "query": "Save"}')
    item = dict(raw_item)
    if not isinstance(item.get("type"), str) or not item["type"].strip():
        alt_act = item.get("action")
        if isinstance(alt_act, str) and alt_act.strip():
            act_str = alt_act.strip()
            if act_str in ALLOWED_AX_ACTIONS:
                item["type"] = "ax_action"
                item["action"] = act_str
            else:
                item["type"] = act_str
    raw_type = item.get("type")
    if not isinstance(raw_type, str) or not raw_type.strip():
        raise ValueError('Each action must be an object with a string type, e.g. {"type": "click", "query": "Save"}')
    kind = ACTION_TYPE_ALIASES.get(raw_type.strip(), raw_type.strip())
    item["type"] = kind
    if item.get("element") is None:
        for alias_key in ("index", "ref", "element_index", "element_token"):
            if item.get(alias_key) is not None:
                item["element"] = item[alias_key]
                break
    if kind in {"set_value", "text", "paste"} and item.get("value") is None and item.get("text") is not None:
        item["value"] = item["text"]
    if kind in {"wait_ms", "wait_change", "wait_ready"} and item.get("ms") is None:
        for alias_key in ("wait_ms", "duration_ms", "timeout_ms"):
            if item.get(alias_key) is not None:
                item["ms"] = item[alias_key]
                break
    return item


def _validate_query_selector(item: dict, prefix: str = "") -> dict:
    q_key = f"{prefix}query"
    if q_key not in item or item[q_key] is None:
        return {}
    q_val = item[q_key]
    if not isinstance(q_val, str) or not 1 <= len(q_val.strip()) <= 256:
        raise ValueError(f"{q_key} must be a non-empty string of at most 256 characters")
    sel = {q_key: q_val.strip()}
    r_key = f"{prefix}role"
    if item.get(r_key) is not None:
        r_val = item[r_key]
        if not isinstance(r_val, str) or not 1 <= len(r_val.strip()) <= 64:
            raise ValueError(f"{r_key} must be a non-empty string")
        sel[r_key] = r_val.strip()
    ex_key = f"{prefix}exact"
    if item.get(ex_key) is not None:
        if type(item[ex_key]) is not bool:
            raise ValueError(f"{ex_key} must be a boolean")
        if item[ex_key]:
            sel[ex_key] = True
    nth_key = f"{prefix}nth"
    if item.get(nth_key) is not None:
        nth_val = item[nth_key]
        if type(nth_val) is not int or not 0 <= nth_val < MAX_ELEMENTS_LIMIT:
            raise ValueError(f"{nth_key} must be a non-negative integer")
        if nth_val > 0:
            sel[nth_key] = nth_val
    if not prefix and item.get("wait_ms") is not None:
        w_ms = item["wait_ms"]
        if type(w_ms) is not int or not 0 <= w_ms <= MAX_WAIT_MS:
            raise ValueError(f"wait_ms selector timeout must be an integer between 0 and {MAX_WAIT_MS}")
        sel["wait_ms"] = w_ms
    return sel


def _attach_common_step_flags(entry: dict, item: dict) -> dict:
    if "required" in item and item["required"] is not None:
        if type(item["required"]) is not bool:
            raise ValueError("required flag must be a boolean")
        if item["required"]:
            entry["required"] = True
    return entry


def validate_actions(actions):
    actions = _unwrap_actions_payload(actions)
    if not isinstance(actions, list) or not 1 <= len(actions) <= MAX_ACTIONS:
        raise ValueError(
            f'Provide between 1 and {MAX_ACTIONS} actions in a list, e.g. [{{"type": "click", "query": "Continue"}}, {{"type": "wait_ready", "ms": 2500}}]'
        )
    normalized = []
    for raw_item in actions:
        item = _normalize_action_item(raw_item)
        kind = item["type"]
        if kind == "move":
            q_sel = _validate_query_selector(item)
            if item.get("element") is not None:
                elem_ref = _validate_element_ref(item["element"], "Move element")
                entry = {"type": "move", "element": elem_ref}
            elif q_sel:
                entry = {"type": "move", **q_sel}
            else:
                if type(item.get("x")) is not int or type(item.get("y")) is not int:
                    raise ValueError("Move action requires integer x and y coordinates, element, or query")
                if item["x"] < 0 or item["y"] < 0:
                    raise ValueError("Move coordinates must be non-negative window-relative integers")
                entry = {"type": "move", "x": item["x"], "y": item["y"]}
            normalized.append(_attach_common_step_flags(entry, item))
        elif kind == "click":
            button = item.get("button", "left")
            if button not in {"left", "right", "middle"}:
                raise ValueError("Click button must be left, right, or middle")
            double = item.get("double", False)
            if type(double) is not bool:
                raise ValueError("Click double flag must be a boolean")
            hold_ms = item.get("hold_ms")
            if hold_ms is not None and (type(hold_ms) is not int or not 0 <= hold_ms <= 2000):
                raise ValueError("Click hold_ms must be an integer between 0 and 2000")
            q_sel = _validate_query_selector(item)
            if item.get("element") is not None:
                elem_ref = _validate_element_ref(item["element"], "Click element")
                entry = {"type": "click", "element": elem_ref, "button": button, "double": double}
            elif q_sel:
                entry = {"type": "click", **q_sel, "button": button, "double": double}
            else:
                if type(item.get("x")) is not int or type(item.get("y")) is not int:
                    raise ValueError("Click action requires integer x and y coordinates, element, or query")
                if item["x"] < 0 or item["y"] < 0:
                    raise ValueError("Click coordinates must be non-negative window-relative integers")
                entry = {"type": "click", "x": item["x"], "y": item["y"], "button": button, "double": double}
            if hold_ms is not None:
                entry["hold_ms"] = hold_ms
            normalized.append(_attach_common_step_flags(entry, item))
        elif kind == "drag":
            button = item.get("button", "left")
            if button not in {"left", "right", "middle"}:
                raise ValueError("Drag button must be left, right, or middle")
            steps = item.get("steps", 8)
            if type(steps) is not int or not 1 <= steps <= 64:
                raise ValueError("Drag steps must be an integer between 1 and 64")
            hold_ms = item.get("hold_ms", 120)
            if type(hold_ms) is not int or not 0 <= hold_ms <= 2000:
                raise ValueError("Drag hold_ms must be an integer between 0 and 2000")
            entry = {"type": "drag", "button": button, "steps": steps, "hold_ms": hold_ms}
            from_elem = item.get("from_element") if item.get("from_element") is not None else item.get("element")
            from_q = _validate_query_selector(item, prefix="from_")
            if from_elem is not None:
                entry["from_element"] = _validate_element_ref(from_elem, "Drag from_element")
            elif from_q:
                entry.update(from_q)
            else:
                fx = item.get("from_x") if item.get("from_x") is not None else item.get("x")
                fy = item.get("from_y") if item.get("from_y") is not None else item.get("y")
                if type(fx) is not int or type(fy) is not int or fx < 0 or fy < 0:
                    raise ValueError("Drag action requires non-negative integer from_x/from_y, from_element, or from_query")
                entry["from_x"] = fx
                entry["from_y"] = fy
            to_q = _validate_query_selector(item, prefix="to_")
            if item.get("to_element") is not None:
                entry["to_element"] = _validate_element_ref(item["to_element"], "Drag to_element")
            elif to_q:
                entry.update(to_q)
            else:
                tx = item.get("to_x")
                ty = item.get("to_y")
                if type(tx) is not int or type(ty) is not int or tx < 0 or ty < 0:
                    raise ValueError("Drag action requires non-negative integer to_x/to_y, to_element, or to_query")
                entry["to_x"] = tx
                entry["to_y"] = ty
            normalized.append(_attach_common_step_flags(entry, item))
        elif kind == "scroll":
            if type(item.get("delta")) is not int or item["delta"] == 0 or abs(item["delta"]) > 12000:
                raise ValueError("Scroll action requires a non-zero integer delta within bounds")
            q_sel = _validate_query_selector(item)
            if item.get("element") is not None:
                elem_ref = _validate_element_ref(item["element"], "Scroll element")
                entry = {"type": "scroll", "element": elem_ref, "delta": item["delta"]}
            elif q_sel:
                entry = {"type": "scroll", **q_sel, "delta": item["delta"]}
            else:
                if type(item.get("x")) is not int or type(item.get("y")) is not int:
                    raise ValueError("Scroll action requires integer x, y, and delta (or element/query and delta)")
                if item["x"] < 0 or item["y"] < 0:
                    raise ValueError("Scroll coordinates must be non-negative")
                entry = {"type": "scroll", "x": item["x"], "y": item["y"], "delta": item["delta"]}
            normalized.append(_attach_common_step_flags(entry, item))
        elif kind == "set_value":
            q_sel = _validate_query_selector(item)
            value = item.get("value")
            if not isinstance(value, str) or len(value) > MAX_TEXT_LENGTH:
                raise ValueError("set_value action requires a string value of at most 4096 characters")
            submit = item.get("submit", False)
            if type(submit) is not bool:
                raise ValueError("set_value submit flag must be a boolean")
            if item.get("element") is not None:
                elem_ref = _validate_element_ref(item["element"], "set_value element")
                entry = {"type": "set_value", "element": elem_ref, "value": value}
            elif q_sel:
                entry = {"type": "set_value", **q_sel, "value": value}
            else:
                _validate_element_ref(None, "set_value element")
            if submit:
                entry["submit"] = True
            normalized.append(_attach_common_step_flags(entry, item))
        elif kind == "text":
            value = item.get("value")
            if not isinstance(value, str) or not 1 <= len(value) <= MAX_TEXT_LENGTH:
                raise ValueError("Text action requires a non-empty string of at most 4096 characters")
            normalized.append(_attach_common_step_flags({"type": "text", "value": value}, item))
        elif kind == "paste":
            value = item.get("value")
            if not isinstance(value, str) or not 1 <= len(value) <= MAX_TEXT_LENGTH:
                raise ValueError("Paste action requires a non-empty string of at most 4096 characters")
            entry = {"type": "paste", "value": value}
            q_sel = _validate_query_selector(item)
            if item.get("element") is not None:
                entry["element"] = _validate_element_ref(item["element"], "Paste element")
            elif q_sel:
                entry.update(q_sel)
            normalized.append(_attach_common_step_flags(entry, item))
        elif kind == "key":
            raw_key = item.get("key") if item.get("key") is not None else item.get("value")
            if raw_key is not None:
                if not isinstance(raw_key, str) or not 1 <= len(raw_key.strip()) <= 64:
                    raise ValueError("Key action string must be a non-empty key or chord name")
                _parse_key_chord(raw_key.strip())
                entry = {"type": "key", "key": raw_key.strip()}
            else:
                code = item.get("code")
                if type(code) is not int or not 1 <= code <= 255:
                    raise ValueError("Key action requires an integer virtual key code between 1 and 255 or a key string")
                entry = {"type": "key", "code": code}
            normalized.append(_attach_common_step_flags(entry, item))
        elif kind == "ax_action":
            act_name = item.get("action", "AXPress")
            if not isinstance(act_name, str) or act_name not in ALLOWED_AX_ACTIONS:
                raise ValueError(f"ax_action requires a valid action in {sorted(ALLOWED_AX_ACTIONS)}")
            q_sel = _validate_query_selector(item)
            if item.get("element") is not None:
                elem_ref = _validate_element_ref(item["element"], "ax_action element")
                entry = {"type": "ax_action", "element": elem_ref, "action": act_name}
            elif q_sel:
                entry = {"type": "ax_action", **q_sel, "action": act_name}
            else:
                _validate_element_ref(None, "ax_action element")
            normalized.append(_attach_common_step_flags(entry, item))
        elif kind == "select_file":
            raw_path = item.get("path")
            if not isinstance(raw_path, str) or not raw_path.strip():
                raise ValueError("select_file action requires a non-empty file path")
            try:
                resolved = Path(raw_path).expanduser().resolve(strict=True)
            except OSError as exc:
                raise ValueError(f"select_file path does not exist: {raw_path}") from exc
            if not resolved.is_file():
                raise ValueError(f"select_file path is not a regular file: {resolved}")
            entry = {"type": "select_file", "path": str(resolved)}
            q_sel = _validate_query_selector(item)
            if item.get("element") is not None:
                entry["element"] = _validate_element_ref(item["element"], "select_file element")
            elif q_sel:
                entry.update(q_sel)
            elif "x" in item or "y" in item:
                if type(item.get("x")) is not int or type(item.get("y")) is not int or item["x"] < 0 or item["y"] < 0:
                    raise ValueError("select_file trigger coordinates must be non-negative integers")
                entry["x"] = item["x"]
                entry["y"] = item["y"]
            normalized.append(_attach_common_step_flags(entry, item))
        elif kind == "wait_ms":
            ms = item.get("ms")
            if type(ms) is not int or not 1 <= ms <= MAX_WAIT_MS:
                raise ValueError("wait_ms action requires an integer between 1 and 5000")
            normalized.append({"type": "wait_ms", "ms": ms})
        elif kind == "wait_change":
            ms = item.get("ms", 1500)
            if type(ms) is not int or not 50 <= ms <= MAX_WAIT_MS:
                raise ValueError("wait_change action requires an integer ms between 50 and 5000")
            normalized.append({"type": "wait_change", "ms": ms})
        elif kind == "wait_ready":
            ms = item.get("ms", 2500)
            if type(ms) is not int or not 50 <= ms <= 10_000:
                raise ValueError("wait_ready action requires an integer ms between 50 and 10000")
            q_sel = _validate_query_selector(item)
            normalized.append({"type": "wait_ready", "ms": ms, **q_sel})
        else:
            raise ValueError(f"Unsupported action type: {kind}")
    return normalized


def parse_actions_arg(raw):
    raw_str = str(raw).lstrip("\ufeff").strip()
    if raw_str == "-":
        data = json.loads(sys.stdin.read().lstrip("\ufeff"))
        return validate_actions(_unwrap_actions_payload(data))
    if raw_str.startswith("@"):
        raw_str = raw_str[1:].strip()
    candidate = Path(raw_str).expanduser()
    if not raw_str.startswith("[") and not raw_str.startswith("{") and candidate.is_file():
        data = json.loads(candidate.read_text(encoding="utf-8-sig"))
    else:
        data = json.loads(raw_str)
    return validate_actions(_unwrap_actions_payload(data))


def load_actions_from_cli(actions_json: str = None, actions_file: Path = None):
    if actions_json is not None and actions_file is not None:
        raise ValueError("Provide either --actions-json or --actions-file, not both")
    if actions_file is not None:
        if str(actions_file).strip() == "-":
            return parse_actions_arg("-")
        file_path = Path(actions_file).expanduser().resolve(strict=True)
        if not file_path.is_file():
            raise ValueError(f"Actions file is not a regular file: {file_path}")
        data = json.loads(file_path.read_text(encoding="utf-8-sig"))
        return validate_actions(_unwrap_actions_payload(data))
    if actions_json is not None:
        return parse_actions_arg(actions_json)
    return None


def get_idle_ms():
    plat = current_platform()
    if plat == "windows":
        attach_interactive_desktop()
        user32 = ctypes.windll.user32
        kernel32 = ctypes.windll.kernel32
        info = LASTINPUTINFO()
        info.cbSize = ctypes.sizeof(LASTINPUTINFO)
        if not user32.GetLastInputInfo(ctypes.byref(info)):
            raise ValueError("GetLastInputInfo failed")
        tick = int(kernel32.GetTickCount64()) & 0xFFFFFFFF
        return int((tick - int(info.dwTime)) & 0xFFFFFFFF)
    if plat == "macos":
        try:
            cg_path = ctypes.util.find_library("CoreGraphics") or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
            cg = ctypes.CDLL(cg_path)
            cg.CGEventSourceSecondsSinceLastEventType.argtypes = [ctypes.c_int32, ctypes.c_uint32]
            cg.CGEventSourceSecondsSinceLastEventType.restype = ctypes.c_double
            seconds = float(cg.CGEventSourceSecondsSinceLastEventType(1, 0xFFFFFFFF))
            if seconds >= 0:
                return int(seconds * 1000)
        except Exception:
            pass
        output = subprocess.run(["/usr/sbin/ioreg", "-c", "IOHIDSystem"], capture_output=True, text=True, timeout=5, check=True).stdout
        match = re.search(r'"HIDIdleTime"\s*=\s*(\d+)', output)
        if not match:
            raise ValueError("HIDIdleTime not found in ioreg output")
        return int(match.group(1)) // 1_000_000
    executable = shutil.which("xprintidle")
    if executable:
        output = subprocess.run([executable], capture_output=True, text=True, timeout=5, check=True).stdout.strip()
        return int(output)
    raise ValueError("Idle detection requires xprintidle on Linux")


def _macos_frontmost_pid_native() -> int:
    try:
        sl = ctypes.CDLL("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight")
        asvc = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
        get_front = getattr(sl, "_SLPSGetFrontProcess", None)
        get_pid = getattr(asvc, "GetProcessPID", None)
        if get_front is not None and get_pid is not None:
            get_front.argtypes = [ctypes.c_void_p]
            get_front.restype = ctypes.c_int32
            get_pid.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_int32)]
            get_pid.restype = ctypes.c_int32
            psn = (ctypes.c_uint32 * 2)(0, 0)
            if get_front(ctypes.byref(psn)) == 0:
                pid = ctypes.c_int32(0)
                if get_pid(ctypes.byref(psn), ctypes.byref(pid)) == 0 and pid.value > 0:
                    return int(pid.value)
    except Exception:
        pass
    return 0


def get_foreground_window():
    plat = current_platform()
    if plat == "windows":
        attach_interactive_desktop()
        return int(ctypes.windll.user32.GetForegroundWindow() or 0)
    if plat == "macos":
        native_pid = _macos_frontmost_pid_native()
        if native_pid > 0:
            return native_pid
        if Path("/usr/bin/lsappinfo").is_file():
            front = subprocess.run(["/usr/bin/lsappinfo", "front"], capture_output=True, text=True, timeout=2)
            asn = front.stdout.strip()
            if front.returncode == 0 and asn:
                info = subprocess.run(["/usr/bin/lsappinfo", "info", "-only", "pid", asn], capture_output=True, text=True, timeout=2)
                match = re.search(r'"pid"\s*=\s*(\d+)', info.stdout)
                if match:
                    return int(match.group(1))
        script = 'tell application "System Events" to get unix id of first application process whose frontmost is true'
        res = subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, text=True, timeout=5)
        return int(res.stdout.strip()) if res.returncode == 0 and res.stdout.strip().isdigit() else 0
    executable = shutil.which("xdotool")
    if executable:
        res = subprocess.run([executable, "getactivewindow"], capture_output=True, text=True, timeout=5)
        return int(res.stdout.strip()) if res.returncode == 0 and res.stdout.strip().isdigit() else 0
    return 0


def restore_foreground_window(window_id):
    if not window_id:
        return
    plat = current_platform()
    if plat == "windows":
        user32 = ctypes.windll.user32
        hwnd = ctypes.wintypes.HWND(int(window_id))
        if user32.SetForegroundWindow(hwnd):
            return
        try:
            kernel32 = getattr(ctypes.windll, "kernel32", None)
            if kernel32 is not None and hasattr(user32, "AttachThreadInput") and hasattr(user32, "GetWindowThreadProcessId"):
                fg_hwnd = user32.GetForegroundWindow()
                cur_tid = int(kernel32.GetCurrentThreadId())
                fg_tid = int(user32.GetWindowThreadProcessId(fg_hwnd, None)) if fg_hwnd else 0
                tgt_tid = int(user32.GetWindowThreadProcessId(hwnd, None))
                attached_fg = bool(fg_tid and fg_tid != cur_tid and user32.AttachThreadInput(cur_tid, fg_tid, True))
                attached_tgt = bool(tgt_tid and tgt_tid != cur_tid and tgt_tid != fg_tid and user32.AttachThreadInput(cur_tid, tgt_tid, True))
                try:
                    if hasattr(user32, "BringWindowToTop"):
                        user32.BringWindowToTop(hwnd)
                    user32.SetForegroundWindow(hwnd)
                finally:
                    if attached_tgt:
                        user32.AttachThreadInput(cur_tid, tgt_tid, False)
                    if attached_fg:
                        user32.AttachThreadInput(cur_tid, fg_tid, False)
        except Exception:
            pass
    elif plat == "macos":
        pid = resolve_macos_pid_for_window(window_id)
        script = f'tell application "System Events" to set frontmost of first application process whose unix id is {int(pid)} to true'
        subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, timeout=5)
    elif shutil.which("xdotool"):
        subprocess.run([shutil.which("xdotool"), "windowactivate", str(int(window_id))], capture_output=True, timeout=5)


def get_cursor_pos():
    plat = current_platform()
    if plat == "windows":
        attach_interactive_desktop()
        point = POINT()
        if ctypes.windll.user32.GetCursorPos(ctypes.byref(point)):
            return (int(point.x), int(point.y))
    elif plat == "macos":
        try:
            cg_path = ctypes.util.find_library("CoreGraphics") or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
            cf_path = ctypes.util.find_library("CoreFoundation") or "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
            cg = ctypes.CDLL(cg_path)
            cf = ctypes.CDLL(cf_path)
            cg.CGEventCreate.argtypes = [ctypes.c_void_p]
            cg.CGEventCreate.restype = ctypes.c_void_p
            cg.CGEventGetLocation.argtypes = [ctypes.c_void_p]
            cg.CGEventGetLocation.restype = _CGPoint
            cf.CFRelease.argtypes = [ctypes.c_void_p]
            cf.CFRelease.restype = None
            ev = cg.CGEventCreate(None)
            if ev:
                try:
                    pt = cg.CGEventGetLocation(ev)
                    return (int(round(pt.x)), int(round(pt.y)))
                finally:
                    cf.CFRelease(ev)
        except Exception:
            pass
    return None


def set_cursor_pos(position):
    if position is None:
        return
    plat = current_platform()
    if plat == "windows":
        attach_interactive_desktop()
        ctypes.windll.user32.SetCursorPos(int(position[0]), int(position[1]))
    elif plat == "macos":
        try:
            cg_path = ctypes.util.find_library("CoreGraphics") or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
            cg = ctypes.CDLL(cg_path)
            cg.CGWarpMouseCursorPosition.argtypes = [_CGPoint]
            cg.CGWarpMouseCursorPosition.restype = ctypes.c_int32
            cg.CGAssociateMouseAndMouseCursorPosition.argtypes = [ctypes.c_bool]
            cg.CGAssociateMouseAndMouseCursorPosition.restype = ctypes.c_int32
            cg.CGAssociateMouseAndMouseCursorPosition(True)
            cg.CGWarpMouseCursorPosition(_CGPoint(float(position[0]), float(position[1])))
        except Exception:
            pass


def _windows_process_app_name(pid: int) -> str:
    if pid <= 0 or current_platform() != "windows":
        return ""
    try:
        kernel32 = ctypes.windll.kernel32
        kernel32.OpenProcess.argtypes = [ctypes.wintypes.DWORD, ctypes.wintypes.BOOL, ctypes.wintypes.DWORD]
        kernel32.OpenProcess.restype = ctypes.wintypes.HANDLE
        kernel32.QueryFullProcessImageNameW.argtypes = [
            ctypes.wintypes.HANDLE,
            ctypes.wintypes.DWORD,
            ctypes.wintypes.LPWSTR,
            ctypes.POINTER(ctypes.wintypes.DWORD),
        ]
        kernel32.QueryFullProcessImageNameW.restype = ctypes.wintypes.BOOL
        kernel32.CloseHandle.argtypes = [ctypes.wintypes.HANDLE]
        kernel32.CloseHandle.restype = ctypes.wintypes.BOOL
        hproc = kernel32.OpenProcess(0x1000, False, int(pid))
        if not hproc:
            return ""
        try:
            buf = ctypes.create_unicode_buffer(1024)
            sz = ctypes.wintypes.DWORD(1024)
            if kernel32.QueryFullProcessImageNameW(hproc, 0, buf, ctypes.byref(sz)):
                return Path(buf.value).stem
        finally:
            kernel32.CloseHandle(hproc)
    except Exception:
        pass
    return ""


def _windows_visible_rect(user32, hwnd) -> tuple:
    win_rect = RECT()
    if not user32.GetWindowRect(hwnd, ctypes.byref(win_rect)):
        return None
    win_l, win_t = int(win_rect.left), int(win_rect.top)
    win_w = int(win_rect.right - win_rect.left)
    win_h = int(win_rect.bottom - win_rect.top)
    if win_w <= 0 or win_h <= 0:
        return (win_l, win_t, win_w, win_h, 0, 0, win_w, win_h)
    try:
        dwmapi = getattr(ctypes.windll, "dwmapi", None)
        if dwmapi is not None and hasattr(dwmapi, "DwmGetWindowAttribute"):
            vis_rect = RECT()
            hr = dwmapi.DwmGetWindowAttribute(
                hwnd,
                DWMWA_EXTENDED_FRAME_BOUNDS,
                ctypes.byref(vis_rect),
                ctypes.sizeof(vis_rect),
            )
            if type(hr) is int and hr == 0:
                vis_l, vis_t = int(vis_rect.left), int(vis_rect.top)
                vis_w = int(vis_rect.right - vis_rect.left)
                vis_h = int(vis_rect.bottom - vis_rect.top)
                crop_x = vis_l - win_l
                crop_y = vis_t - win_t
                if vis_w > 0 and vis_h > 0 and 0 <= crop_x < win_w and 0 <= crop_y < win_h and crop_x + vis_w <= win_w + 2 and crop_y + vis_h <= win_h + 2:
                    return (vis_l, vis_t, min(vis_w, win_w - crop_x), min(vis_h, win_h - crop_y), crop_x, crop_y, win_w, win_h)
    except Exception:
        pass
    return (win_l, win_t, win_w, win_h, 0, 0, win_w, win_h)


def inspect_win32_hwnd(user32, hwnd_int, foreground):
    hwnd = ctypes.wintypes.HWND(hwnd_int)
    if not hwnd_int or not user32.IsWindowVisible(hwnd):
        return None
    length = int(user32.GetWindowTextLengthW(hwnd))
    if length <= 0:
        return None
    buffer = ctypes.create_unicode_buffer(length + 1)
    user32.GetWindowTextW(hwnd, buffer, length + 1)
    title = buffer.value.replace("\u200b", "").strip()
    if not title or _is_ignored_window_owner(title):
        return None
    if hasattr(user32, "GetClassNameW"):
        try:
            cls_buf = ctypes.create_unicode_buffer(64)
            user32.GetClassNameW(hwnd, cls_buf, 64)
            if cls_buf.value.strip() in {"Progman", "WorkerW"}:
                return None
        except Exception:
            pass
    try:
        dwmapi = getattr(ctypes.windll, "dwmapi", None)
        if dwmapi is not None and hasattr(dwmapi, "DwmGetWindowAttribute"):
            cloaked = ctypes.c_int(0)
            hr_cloak = dwmapi.DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, ctypes.byref(cloaked), ctypes.sizeof(cloaked))
            if type(hr_cloak) is int and hr_cloak == 0 and cloaked.value != 0:
                return None
    except Exception:
        pass
    geom = _windows_visible_rect(user32, hwnd)
    if geom is None:
        return None
    vis_l, vis_t, width, height, _, _, _, _ = geom
    if width <= 0 or height <= 0:
        return None
    pid = ctypes.c_ulong(0)
    user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    pid_int = int(pid.value)
    app_name = _windows_process_app_name(pid_int)
    if app_name and _is_ignored_window_owner(app_name):
        return None
    entry = {
        "window_id": int(hwnd_int),
        "pid": pid_int,
        "title": title,
        "bounds": [vis_l, vis_t, width, height],
        "minimized": bool(user32.IsIconic(hwnd)),
        "focused": int(hwnd_int) == foreground,
    }
    if app_name:
        entry["app"] = app_name
    return entry


def _list_macos_windows_coregraphics(include_focused: bool = True):
    cg_path = ctypes.util.find_library("CoreGraphics") or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
    cf_path = ctypes.util.find_library("CoreFoundation") or "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
    cg = ctypes.CDLL(cg_path)
    cf = ctypes.CDLL(cf_path)

    cg.CGWindowListCopyWindowInfo.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    cg.CGWindowListCopyWindowInfo.restype = ctypes.c_void_p
    cf.CFPropertyListCreateData.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_long, ctypes.c_ulong, ctypes.c_void_p]
    cf.CFPropertyListCreateData.restype = ctypes.c_void_p
    cf.CFDataGetLength.argtypes = [ctypes.c_void_p]
    cf.CFDataGetLength.restype = ctypes.c_long
    cf.CFDataGetBytePtr.argtypes = [ctypes.c_void_p]
    cf.CFDataGetBytePtr.restype = ctypes.c_void_p
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None

    # kCGWindowListOptionOnScreenOnly (1) | kCGWindowListExcludeDesktopElements (16) = 17
    win_array = cg.CGWindowListCopyWindowInfo(17, 0)
    if not win_array:
        return None
    try:
        # kCFPropertyListBinaryFormat_v1_0 = 200
        cf_data = cf.CFPropertyListCreateData(None, win_array, 200, 0, None)
        if not cf_data:
            return None
        try:
            length = int(cf.CFDataGetLength(cf_data))
            ptr = cf.CFDataGetBytePtr(cf_data)
            if length <= 0 or not ptr:
                return None
            raw_bytes = ctypes.string_at(ptr, length)
        finally:
            cf.CFRelease(cf_data)
    finally:
        cf.CFRelease(win_array)

    entries = plistlib.loads(raw_bytes)
    if not isinstance(entries, list):
        return None
    front_pid = get_foreground_window() if include_focused else 0
    items = []
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        if int(entry.get("kCGWindowLayer", 0)) != 0:
            continue
        if float(entry.get("kCGWindowAlpha", 1.0)) <= 0.01:
            continue
        bounds = entry.get("kCGWindowBounds") or {}
        x = int(float(bounds.get("X", 0)))
        y = int(float(bounds.get("Y", 0)))
        w = int(float(bounds.get("Width", 0)))
        h = int(float(bounds.get("Height", 0)))
        if w < 32 or h < 32:
            continue
        wid = int(entry.get("kCGWindowNumber", 0))
        pid = int(entry.get("kCGWindowOwnerPID", 0))
        if wid <= 0 or pid <= 0:
            continue
        owner = str(entry.get("kCGWindowOwnerName") or "").strip()
        name = str(entry.get("kCGWindowName") or "").strip()
        if _is_ignored_window_owner(owner) or _is_ignored_window_owner(name):
            continue
        title = f"{owner} - {name}" if owner and name and name != owner else (name or owner or f"Window {wid}")
        items.append(
            {
                "window_id": wid,
                "pid": pid,
                "app": owner or title,
                "title": title,
                "bounds": [x, y, w, h],
                "minimized": False,
                "focused": pid == front_pid,
            }
        )
    return items


def resolve_macos_pid_for_window(window_id: int) -> int:
    window_id = int(window_id)
    try:
        for item in _fast_window_metadata_list():
            if int(item.get("window_id", 0)) == window_id:
                return int(item.get("pid", window_id))
            if int(item.get("pid", 0)) == window_id:
                return window_id
    except Exception:
        pass
    return window_id


_ORIG_GET_FOREGROUND_WINDOW = get_foreground_window
_ORIG_RESOLVE_MACOS_PID = resolve_macos_pid_for_window


def _window_focus_id(window_id: int) -> int:
    wid = int(window_id or 0)
    if not wid:
        return 0
    if current_platform() == "macos" and (
        resolve_macos_pid_for_window is not _ORIG_RESOLVE_MACOS_PID
        or get_foreground_window is _ORIG_GET_FOREGROUND_WINDOW
    ):
        return int(resolve_macos_pid_for_window(wid))
    return wid


def _window_backing_scale(window_id: int, image_size: tuple) -> tuple:
    if current_platform() != "macos" or not image_size or len(image_size) != 2:
        return (1.0, 1.0)
    iw, ih = int(image_size[0]), int(image_size[1])
    if iw <= 0 or ih <= 0:
        return (1.0, 1.0)
    try:
        for item in _fast_window_metadata_list():
            if int(item.get("window_id", 0)) == int(window_id):
                bounds = item.get("bounds") or []
                if len(bounds) == 4 and int(bounds[2]) > 0 and int(bounds[3]) > 0:
                    sx = iw / float(bounds[2])
                    sy = ih / float(bounds[3])
                    if 1.4 <= sx <= 3.1 and abs(sx - sy) <= 0.15:
                        return (sx, sy)
                break
    except Exception:
        pass
    return (1.0, 1.0)


def list_windows():
    attach_interactive_desktop()
    plat = current_platform()
    if plat == "windows":
        user32 = ctypes.windll.user32
        foreground = int(user32.GetForegroundWindow() or 0)
        items = []
        seen = set()
        enum_proc = _WIN_CALLBACK(ctypes.wintypes.BOOL, ctypes.wintypes.HWND, ctypes.wintypes.LPARAM)

        def callback(hwnd, _):
            if hwnd and int(hwnd) not in seen:
                seen.add(int(hwnd))
                entry = inspect_win32_hwnd(user32, int(hwnd), foreground)
                if entry is not None:
                    items.append(entry)
            return True

        if not user32.EnumWindows(enum_proc(callback), 0) or not items:
            user32.FindWindowExW.argtypes = [ctypes.wintypes.HWND, ctypes.wintypes.HWND, ctypes.wintypes.LPCWSTR, ctypes.wintypes.LPCWSTR]
            user32.FindWindowExW.restype = ctypes.wintypes.HWND
            cursor = None
            for _ in range(4096):
                cursor = user32.FindWindowExW(None, cursor, None, None)
                if not cursor:
                    break
                hwnd_int = int(cursor)
                if hwnd_int not in seen:
                    seen.add(hwnd_int)
                    entry = inspect_win32_hwnd(user32, hwnd_int, foreground)
                    if entry is not None:
                        items.append(entry)
        return items
    if plat == "macos":
        try:
            cg_items = _list_macos_windows_coregraphics()
            if cg_items is not None:
                return cg_items
        except Exception:
            pass
        script = (
            'set output to ""\n'
            'tell application "System Events"\n'
            '  repeat with proc in (every application process whose background only is false)\n'
            '    set pId to unix id of proc\n'
            '    set isFront to frontmost of proc\n'
            '    repeat with win in (every window of proc)\n'
            '      try\n'
            '        set wName to name of win\n'
            '        set {xPos, yPos} to position of win\n'
            '        set {wWidth, wHeight} to size of win\n'
            '        set output to output & pId & "\\t" & isFront & "\\t" & xPos & "\\t" & yPos & "\\t" & wWidth & "\\t" & wHeight & "\\t" & wName & linefeed\n'
            '      end try\n'
            '    end repeat\n'
            '  end repeat\n'
            'end tell\n'
            'return output'
        )
        res = subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, text=True, timeout=10, check=True)
        items = []
        for line in res.stdout.splitlines():
            parts = line.split("\t", 6)
            if len(parts) == 7:
                pid, front, x, y, w, h, title = parts
                if _is_ignored_window_owner(title):
                    continue
                items.append({
                    "window_id": int(pid),
                    "pid": int(pid),
                    "title": title,
                    "bounds": [int(x), int(y), int(w), int(h)],
                    "minimized": False,
                    "focused": front.lower() == "true",
                })
        return items
    executable = shutil.which("wmctrl")
    if executable:
        active = get_foreground_window()
        res = subprocess.run([executable, "-lGpx"], capture_output=True, text=True, timeout=5, check=True)
        items = []
        for line in res.stdout.splitlines():
            parts = line.split(None, 8)
            if len(parts) >= 9:
                wid = int(parts[0], 16)
                pid = int(parts[2])
                x, y, w, h = int(parts[3]), int(parts[4]), int(parts[5]), int(parts[6])
                title = parts[8]
                if _is_ignored_window_owner(title):
                    continue
                items.append({
                    "window_id": wid,
                    "pid": pid,
                    "title": title,
                    "bounds": [x, y, w, h],
                    "minimized": False,
                    "focused": wid == active,
                })
        return items
    raise ValueError("Window enumeration on Linux requires wmctrl")


_ORIG_LIST_WINDOWS = list_windows


def _fast_window_metadata_list() -> list:
    if current_platform() == "macos" and list_windows is _ORIG_LIST_WINDOWS:
        try:
            cg_items = _list_macos_windows_coregraphics(include_focused=False)
            if cg_items is not None:
                return cg_items
        except Exception:
            pass
    return list_windows()


def _filter_and_prioritize_elements(raw_elements: list, max_elements: int, query: str = None, include_chrome: bool = False) -> list:
    has_web_content = any(bool(item.get("in_web_content")) for item in raw_elements)
    filtered = []
    q_norm = query.strip().lower() if isinstance(query, str) and query.strip() else None

    for item in raw_elements:
        if not isinstance(item, dict):
            continue
        role = str(item.get("role", ""))
        label = str(item.get("label", ""))
        value = str(item.get("value", ""))
        in_web = bool(item.get("in_web_content", False))
        is_tab_chrome = bool(item.get("is_tab_chrome", False)) or role in BROWSER_TAB_ROLES
        if has_web_content and not include_chrome and (not in_web or is_tab_chrome):
            continue
        if in_web and q_norm is None and role in {"AXLink", "Hyperlink", "AXImage", "AXGroup"} and not label.strip() and not value.strip():
            continue
        if q_norm is not None:
            haystack = f"{role} {label} {value}".lower()
            if q_norm not in haystack:
                continue
        filtered.append(item)

    if has_web_content and not include_chrome:
        filtered.sort(key=lambda item: int(item.get("content_tier", 1)))

    indexed = []
    for idx, item in enumerate(filtered[:max_elements], start=1):
        bounds = [int(v) for v in item.get("bounds", [0, 0, 0, 0])[:4]]
        bx, by, bw, bh = bounds if len(bounds) == 4 else (0, 0, 0, 0)
        entry = {
            "index": idx,
            "role": str(item.get("role", "AXElement")),
            "label": str(item.get("label", "")),
            "value": str(item.get("value", "")),
            "bounds": [bx, by, bw, bh],
            "center": [bx + max(1, bw) // 2, by + max(1, bh) // 2],
            "enabled": bool(item.get("enabled", True)),
        }
        for optional_key in ("hwnd", "control_id", "element_token", "runtime_id", "in_web_content", "actions"):
            if optional_key in item and item[optional_key] is not None:
                entry[optional_key] = item[optional_key]
        indexed.append(entry)
    return indexed


def _extract_elements_via_cua_driver(window_id: int, pid: int = None, query: str = None, cache_dir: Path = None):
    args = {"window_id": int(window_id), "max_elements": MAX_ELEMENTS_LIMIT, "include_screenshot": False}
    if pid is not None and int(pid) > 0:
        args["pid"] = int(pid)
    if isinstance(query, str) and query.strip():
        args["query"] = query.strip()
    result = _cua_call("get_window_state", args, use_daemon=True, cache_dir=cache_dir, timeout=6.0)
    if not isinstance(result, dict):
        return None
    structured = result.get("structuredContent") if isinstance(result.get("structuredContent"), dict) else result
    raw_elems = structured.get("elements")
    if not isinstance(raw_elems, list):
        return None

    win_x, win_y, win_w, win_h = 0, 0, 0, 0
    win_info = structured.get("window") or {}
    w_bounds = win_info.get("bounds") or structured.get("window_bounds") or {}
    if isinstance(w_bounds, dict) and (w_bounds.get("w") or w_bounds.get("width")):
        win_x = int(round(float(w_bounds.get("x", 0) or 0)))
        win_y = int(round(float(w_bounds.get("y", 0) or 0)))
        win_w = int(round(float(w_bounds.get("w") or w_bounds.get("width") or 0)))
        win_h = int(round(float(w_bounds.get("h") or w_bounds.get("height") or 0)))

    by_idx = {}
    web_area_indices = set()
    parent_of_web_area = set()
    child_text_by_parent = {}
    for el in raw_elems:
        if not isinstance(el, dict):
            continue
        e_idx = el.get("element_index")
        if e_idx is not None:
            by_idx[int(e_idx)] = el
        e_role = str(el.get("role") or "")
        if e_role == "AXWindow" and win_w <= 0:
            fr = el.get("frame") or el.get("bounds") or {}
            if isinstance(fr, dict):
                win_x = int(round(float(fr.get("x", 0) or 0)))
                win_y = int(round(float(fr.get("y", 0) or 0)))
                win_w = int(round(float(fr.get("w") or fr.get("width") or 0)))
                win_h = int(round(float(fr.get("h") or fr.get("height") or 0)))
        if e_role == "AXWebArea" and e_idx is not None:
            web_area_indices.add(int(e_idx))
        if e_role in {"AXStaticText", "AXHeading", "AXImage"} and el.get("parent_index") is not None:
            cand = str(el.get("label") or el.get("value") or "").strip()[:96]
            if cand and cand.lower() != "none":
                child_text_by_parent.setdefault(int(el["parent_index"]), cand)

    for w_idx in web_area_indices:
        cur = by_idx.get(w_idx, {}).get("parent_index")
        seen = set()
        while cur is not None and int(cur) not in seen:
            seen.add(int(cur))
            if int(cur) in web_area_indices:
                parent_of_web_area.add(int(cur))
            cur = by_idx.get(int(cur), {}).get("parent_index")

    inner_web_areas = web_area_indices - parent_of_web_area

    def _classify_ancestry(el_dict):
        e_idx = el_dict.get("element_index")
        if e_idx is None:
            return bool(el_dict.get("in_web_content", False)), str(el_dict.get("role", "")) in BROWSER_TAB_ROLES, False, 1
        in_inner_web = False
        in_tab_strip = False
        in_menu_bar = False
        content_tier = 1
        cur = int(e_idx)
        seen = set()
        while cur is not None and cur not in seen:
            seen.add(cur)
            node = by_idx.get(cur)
            if not isinstance(node, dict):
                break
            n_role = str(node.get("role") or "")
            n_label = str(node.get("label") or "").strip().lower()
            if cur in inner_web_areas:
                in_inner_web = True
            if n_role in {"AXMenuBar", "AXMenuBarItem"}:
                in_menu_bar = True
            if n_role in {"AXDialog", "AXSheet", "AXPopover", "AXAlertDialog", "AXLandmarkMain"}:
                content_tier = 0
            elif content_tier != 0 and n_role == "AXLandmarkContentInfo":
                content_tier = 2
            if n_role in BROWSER_TAB_ROLES or (n_role in {"AXToolbar", "AXTabGroup"} and n_label in {"tabs", "tab bar", "panels"}):
                in_tab_strip = True
            p = node.get("parent_index")
            cur = int(p) if p is not None else None
        if not inner_web_areas:
            in_inner_web = bool(el_dict.get("in_web_content", False)) and not in_tab_strip and not in_menu_bar
        return in_inner_web, in_tab_strip, in_menu_bar, content_tier

    skip_container_roles = {
        "AXWindow",
        "AXWebArea",
        "AXToolbar",
        "AXTabGroup",
        "AXSplitter",
        "AXScrollArea",
        "AXGroup",
        "AXList",
        "AXSection",
        "AXLandmarkMain",
        "AXLandmarkNavigation",
        "AXLandmarkBanner",
        "AXLandmarkContentInfo",
        "AXImage",
        "AXMenuBar",
        "AXMenuBarItem",
        "AXMenu",
    }
    interactive_roles = {
        "AXButton",
        "AXLink",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXCheckBox",
        "AXRadioButton",
        "AXPopUpButton",
        "AXComboBox",
        "AXMenuButton",
        "AXMenuItem",
        "AXTab",
        "AXSlider",
        "AXDisclosureTriangle",
        "Button",
        "Edit",
        "ComboBox",
        "CheckBox",
        "RadioButton",
        "Hyperlink",
        "MenuItem",
    }
    q_has_filter = bool(isinstance(query, str) and query.strip())
    converted = []
    for el in raw_elems:
        if not isinstance(el, dict):
            continue
        role = str(el.get("role") or "AXElement")
        if role in skip_container_roles:
            continue
        el_actions = list(el.get("actions") or [])
        is_interactive = role in interactive_roles or ("AXPress" in el_actions and role not in {"AXStaticText", "AXHeading"})
        if not is_interactive and not q_has_filter:
            continue
        raw_box = el.get("bounds") or el.get("frame")
        if not isinstance(raw_box, dict):
            continue
        uses_screen_frame = "frame" in el and "bounds" not in el
        raw_x = float(raw_box.get("x", 0) or 0)
        raw_y = float(raw_box.get("y", 0) or 0)
        rw = int(round(float(raw_box.get("w") or raw_box.get("width") or 0)))
        rh = int(round(float(raw_box.get("h") or raw_box.get("height") or 0)))
        if rw <= 2 or rh <= 2:
            continue
        rx = int(round(raw_x)) - (win_x if uses_screen_frame else 0)
        ry = int(round(raw_y)) - (win_y if uses_screen_frame else 0)
        if win_w > 0 and win_h > 0 and (rx + rw <= 0 or ry + rh <= 0 or rx >= win_w or ry >= win_h):
            continue
        label = str(el.get("label") or "").strip()
        val = str(el.get("value") or "").strip()[:160]
        if label.lower() == "none":
            label = ""
        if val.lower() == "none":
            val = ""
        if not label and role in {"AXLink", "AXButton", "AXMenuItem", "AXTab"} and el.get("element_index") is not None:
            label = child_text_by_parent.get(int(el["element_index"]), "")
        in_web, is_tab_chrome, in_menu_bar, content_tier = _classify_ancestry(el)
        if in_menu_bar:
            continue
        bx = max(0, rx)
        by = max(0, ry)
        if not label and bx <= 80 and by <= 24 and rw <= 18 and rh <= 18:
            is_tab_chrome = True
        converted.append(
            {
                "role": role,
                "label": label,
                "value": val,
                "bounds": [bx, by, rw, rh],
                "enabled": bool(el.get("enabled", True)),
                "element_token": el.get("element_token"),
                "in_web_content": in_web,
                "is_tab_chrome": is_tab_chrome,
                "content_tier": content_tier,
                "actions": el_actions,
            }
        )
    return converted


def _load_macos_ax_cf():
    app_services = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
    cf_path = ctypes.util.find_library("CoreFoundation") or "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
    ax = ctypes.CDLL(app_services)
    cf = ctypes.CDLL(cf_path)

    ax.AXUIElementCreateApplication.argtypes = [ctypes.c_int32]
    ax.AXUIElementCreateApplication.restype = ctypes.c_void_p
    ax.AXUIElementCopyAttributeValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    ax.AXUIElementCopyAttributeValue.restype = ctypes.c_int32
    ax.AXUIElementSetAttributeValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
    ax.AXUIElementSetAttributeValue.restype = ctypes.c_int32
    ax.AXUIElementPerformAction.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    ax.AXUIElementPerformAction.restype = ctypes.c_int32
    ax.AXValueGetValue.argtypes = [ctypes.c_void_p, ctypes.c_int32, ctypes.c_void_p]
    ax.AXValueGetValue.restype = ctypes.c_bool

    cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype = ctypes.c_void_p
    cf.CFStringGetLength.argtypes = [ctypes.c_void_p]
    cf.CFStringGetLength.restype = ctypes.c_long
    cf.CFStringGetCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32]
    cf.CFStringGetCString.restype = ctypes.c_bool
    cf.CFArrayGetCount.argtypes = [ctypes.c_void_p]
    cf.CFArrayGetCount.restype = ctypes.c_long
    cf.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]
    cf.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
    cf.CFGetTypeID.argtypes = [ctypes.c_void_p]
    cf.CFGetTypeID.restype = ctypes.c_ulong
    cf.CFStringGetTypeID.argtypes = []
    cf.CFStringGetTypeID.restype = ctypes.c_ulong
    cf.CFArrayGetTypeID.argtypes = []
    cf.CFArrayGetTypeID.restype = ctypes.c_ulong
    cf.CFBooleanGetTypeID.argtypes = []
    cf.CFBooleanGetTypeID.restype = ctypes.c_ulong
    cf.CFBooleanGetValue.argtypes = [ctypes.c_void_p]
    cf.CFBooleanGetValue.restype = ctypes.c_bool
    cf.CFRetain.argtypes = [ctypes.c_void_p]
    cf.CFRetain.restype = ctypes.c_void_p
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None

    k_utf8 = 0x08000100
    str_type_id = cf.CFStringGetTypeID()
    arr_type_id = cf.CFArrayGetTypeID()
    bool_type_id = cf.CFBooleanGetTypeID()
    attr_cache = {}

    def cf_str(name: str):
        if name not in attr_cache:
            attr_cache[name] = cf.CFStringCreateWithCString(None, name.encode("utf-8"), k_utf8)
        return attr_cache[name]

    def copy_attr(elem, name: str):
        val = ctypes.c_void_p()
        err = ax.AXUIElementCopyAttributeValue(elem, cf_str(name), ctypes.byref(val))
        return val.value if err == 0 and val.value else None

    def cf_to_str(ref) -> str:
        if not ref or cf.CFGetTypeID(ref) != str_type_id:
            return ""
        length = int(cf.CFStringGetLength(ref))
        if length <= 0:
            return ""
        buf = ctypes.create_string_buffer(length * 4 + 4)
        if cf.CFStringGetCString(ref, buf, len(buf), k_utf8):
            return buf.value.decode("utf-8", errors="replace").strip()
        return ""

    def get_str_attr(elem, name: str) -> str:
        ref = copy_attr(elem, name)
        if not ref:
            return ""
        try:
            return cf_to_str(ref)
        finally:
            cf.CFRelease(ref)

    def get_abs_bounds(elem):
        pos_ref = copy_attr(elem, "AXPosition")
        sz_ref = copy_attr(elem, "AXSize")
        if not pos_ref or not sz_ref:
            if pos_ref:
                cf.CFRelease(pos_ref)
            if sz_ref:
                cf.CFRelease(sz_ref)
            return None
        try:
            pt = _CGPoint()
            sz = _CGSize()
            if not ax.AXValueGetValue(pos_ref, 1, ctypes.byref(pt)) or not ax.AXValueGetValue(sz_ref, 2, ctypes.byref(sz)):
                return None
            return (int(round(pt.x)), int(round(pt.y)), int(round(sz.width)), int(round(sz.height)))
        finally:
            cf.CFRelease(pos_ref)
            cf.CFRelease(sz_ref)

    def pick_target_ax_window(app_ref, win_x: int, win_y: int):
        wins_ref = copy_attr(app_ref, "AXWindows")
        if wins_ref and cf.CFGetTypeID(wins_ref) == arr_type_id:
            try:
                count = int(cf.CFArrayGetCount(wins_ref))
                chosen = None
                for i in range(count):
                    w_ptr = cf.CFArrayGetValueAtIndex(wins_ref, i)
                    if not w_ptr:
                        continue
                    wb = get_abs_bounds(w_ptr)
                    if wb and abs(wb[0] - win_x) <= 24 and abs(wb[1] - win_y) <= 24:
                        chosen = w_ptr
                        break
                    if chosen is None:
                        chosen = w_ptr
                if chosen is not None:
                    return cf.CFRetain(chosen)
            finally:
                cf.CFRelease(wins_ref)
        return None

    def release_cache():
        for s_ref in attr_cache.values():
            if s_ref:
                cf.CFRelease(s_ref)
        attr_cache.clear()

    return {
        "ax": ax,
        "cf": cf,
        "k_utf8": k_utf8,
        "arr_type_id": arr_type_id,
        "bool_type_id": bool_type_id,
        "cf_str": cf_str,
        "copy_attr": copy_attr,
        "get_str_attr": get_str_attr,
        "get_abs_bounds": get_abs_bounds,
        "pick_target_ax_window": pick_target_ax_window,
        "release_cache": release_cache,
    }


def _collect_macos_ax_children(copy_attr, cf, arr_type_id, node, role: str, max_children: int = 200) -> list:
    attr_order = (
        ("AXVisibleChildren", "AXChildren", "AXContents")
        if role in {"AXTable", "AXOutline", "AXList"}
        else ("AXChildren", "AXVisibleChildren", "AXContents")
    )
    for child_attr in attr_order:
        ch_ref = copy_attr(node, child_attr)
        if not ch_ref:
            continue
        children = []
        try:
            if cf.CFGetTypeID(ch_ref) == arr_type_id:
                c_len = min(int(cf.CFArrayGetCount(ch_ref)), int(max_children))
                for idx in range(c_len):
                    c_ptr = cf.CFArrayGetValueAtIndex(ch_ref, idx)
                    if c_ptr:
                        children.append(cf.CFRetain(c_ptr))
        finally:
            cf.CFRelease(ch_ref)
        if children:
            return children
    return []


def _extract_macos_elements_native_ax(pid: int, win_x: int, win_y: int, win_w: int, win_h: int, max_nodes: int = 2400) -> list:
    h = _load_macos_ax_cf()
    ax = h["ax"]
    cf = h["cf"]
    copy_attr = h["copy_attr"]
    get_str_attr = h["get_str_attr"]
    get_bounds = h["get_abs_bounds"]

    app_ref = ax.AXUIElementCreateApplication(int(pid))
    if not app_ref:
        h["release_cache"]()
        return []
    out = []
    queue = []
    try:
        k_true = None
        try:
            k_true = ctypes.c_void_p.in_dll(cf, "kCFBooleanTrue").value
            if k_true:
                # Start with AXManualAccessibility only to avoid Chromium/Blink AXMode::kComplete crashes
                ax.AXUIElementSetAttributeValue(app_ref, h["cf_str"]("AXManualAccessibility"), k_true)
        except Exception:
            pass

        interactive_roles = {
            "AXButton",
            "AXLink",
            "AXTextField",
            "AXTextArea",
            "AXSearchField",
            "AXCheckBox",
            "AXRadioButton",
            "AXPopUpButton",
            "AXComboBox",
            "AXMenuButton",
            "AXMenuItem",
            "AXTab",
            "AXSlider",
            "AXRow",
            "AXStaticText",
            "AXHeading",
        }

        def _walk_once() -> list:
            pass_out = []
            chosen_win = h["pick_target_ax_window"](app_ref, win_x, win_y)
            if chosen_win is not None:
                queue.append((chosen_win, 0, False, 1, False))
            visited = 0
            pruned = 0
            has_nested_web = False
            while queue and visited < max_nodes and (visited + pruned) < max_nodes * 4:
                node, web_depth, in_tab_strip, tier, parent_tiny = queue.pop(0)
                try:
                    role = get_str_attr(node, "AXRole")
                    if role in {"AXMenuBar", "AXMenuBarItem"}:
                        continue
                    b = get_bounds(node)
                    subrole = get_str_attr(node, "AXSubrole")
                    is_tiny = (role not in {"AXWindow", "AXWebArea", "AXApplication"}) and (
                        (b is not None and (b[2] <= 2 or b[3] <= 2)) or subrole == "AXEmptyGroup"
                    )
                    off_win = (
                        b is not None
                        and win_w > 0
                        and win_h > 0
                        and (b[0] - win_x + b[2] <= 0 or b[1] - win_y + b[3] <= 0 or b[0] - win_x >= win_w or b[1] - win_y >= win_h)
                    )
                    if parent_tiny and (is_tiny or off_win):
                        pruned += 1
                        continue
                    visited += 1
                    node_label_low = (get_str_attr(node, "AXTitle") or get_str_attr(node, "AXDescription")).lower()
                    next_web_depth = (web_depth + 1) if role == "AXWebArea" else web_depth
                    if next_web_depth >= 2:
                        has_nested_web = True
                    now_in_web = next_web_depth >= 1
                    now_tab_strip = in_tab_strip or role in BROWSER_TAB_ROLES or (
                        role in {"AXToolbar", "AXTabGroup"} and node_label_low in {"tabs", "tab bar", "panels"}
                    )
                    now_tier = 0 if role in {"AXDialog", "AXSheet", "AXPopover", "AXAlertDialog", "AXLandmarkMain"} else (2 if (tier != 0 and role == "AXLandmarkContentInfo") else tier)
                    if b and b[2] > 2 and b[3] > 2 and role in interactive_roles:
                        rel_x = b[0] - win_x
                        rel_y = b[1] - win_y
                        bw, bh = b[2], b[3]
                        if not (win_w > 0 and win_h > 0 and (rel_x + bw <= 0 or rel_y + bh <= 0 or rel_x >= win_w or rel_y >= win_h)):
                            label = (
                                get_str_attr(node, "AXTitle")
                                or get_str_attr(node, "AXDescription")
                                or get_str_attr(node, "AXHelp")
                            )
                            val = get_str_attr(node, "AXValue")[:160]
                            if role != "AXStaticText" or label or val:
                                en_ref = copy_attr(node, "AXEnabled")
                                enabled = True
                                if en_ref:
                                    if cf.CFGetTypeID(en_ref) == h["bool_type_id"]:
                                        enabled = bool(cf.CFBooleanGetValue(en_ref))
                                    cf.CFRelease(en_ref)
                                pass_out.append(
                                    {
                                        "role": role,
                                        "label": label,
                                        "value": val,
                                        "bounds": [max(0, rel_x), max(0, rel_y), bw, bh],
                                        "enabled": enabled,
                                        "in_web_content": now_in_web,
                                        "web_depth": next_web_depth,
                                        "is_tab_chrome": now_tab_strip,
                                        "content_tier": now_tier,
                                    }
                                )
                    children = _collect_macos_ax_children(copy_attr, cf, h["arr_type_id"], node, role, max_children=200)
                    for c_ptr in children:
                        if len(queue) + visited < max_nodes * 2:
                            queue.append((c_ptr, next_web_depth, now_tab_strip, now_tier, is_tiny))
                        else:
                            cf.CFRelease(c_ptr)
                finally:
                    cf.CFRelease(node)
            for leftover in queue:
                cf.CFRelease(leftover[0])
            queue.clear()
            if has_nested_web:
                for elem in pass_out:
                    if elem.get("web_depth", 0) == 1:
                        elem["content_tier"] = 3
            return pass_out

        out = _walk_once()
        # Fallback to AXEnhancedUserInterface only when first pass found no web DOM (e.g. Firefox/Zen Gecko)
        if k_true and (not any(e.get("in_web_content") for e in out)) and (any(e.get("is_tab_chrome") for e in out) or len(out) <= 8):
            try:
                ax.AXUIElementSetAttributeValue(app_ref, h["cf_str"]("AXEnhancedUserInterface"), k_true)
                time.sleep(0.15)
                retry_out = _walk_once()
                if len(retry_out) > len(out) or any(e.get("in_web_content") for e in retry_out):
                    out = retry_out
            except Exception:
                pass
    finally:
        for leftover in queue:
            cf.CFRelease(leftover[0])
        h["release_cache"]()
        cf.CFRelease(app_ref)
    return out


MODERN_WINDOWS_RENDER_CLASSES = {
    "Chrome_RenderWidgetHostHWND",
    "Chrome_WidgetWin_0",
    "Chrome_WidgetWin_1",
    "Intermediate D3D Window",
    "CefBrowserWindow",
    "MozillaWindowClass",
    "ApplicationFrameInputSinkWindow",
    "ApplicationFrameWindow",
    "Windows.UI.Core.CoreWindow",
    "Microsoft.UI.Content.DesktopChildSiteBridge",
    "WinUIDesktopWin32WindowClass",
    "CabinetWClass",
    "DirectUIHWND",
    "Qt5QWindowIcon",
    "Qt6QWindowIcon",
    "SDL_app",
}


class _GUID(ctypes.Structure):
    _fields_ = [
        ("Data1", ctypes.c_ulong),
        ("Data2", ctypes.c_ushort),
        ("Data3", ctypes.c_ushort),
        ("Data4", ctypes.c_ubyte * 8),
    ]


def _wake_windows_accessibility(root_hwnd_int: int, child_hwnd_ints: list = None) -> None:
    if current_platform() != "windows":
        return
    try:
        oleacc = getattr(ctypes.windll, "oleacc", None)
        if oleacc is None or not hasattr(oleacc, "AccessibleObjectFromWindow"):
            return
        iid_iaccessible = _GUID(
            0x618736E0,
            0x3C3D,
            0x11CF,
            (ctypes.c_ubyte * 8)(0x81, 0x0C, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71),
        )
        objid_client = ctypes.c_uint32(0xFFFFFFFC).value
        release_proto = _WIN_CALLBACK(ctypes.c_ulong, ctypes.c_void_p)
        targets = [int(root_hwnd_int)]
        for ch in child_hwnd_ints or []:
            if int(ch) and int(ch) not in targets:
                targets.append(int(ch))
        for hwnd_val in targets[:8]:
            ptr = ctypes.c_void_p()
            hr = oleacc.AccessibleObjectFromWindow(
                ctypes.wintypes.HWND(hwnd_val),
                objid_client,
                ctypes.byref(iid_iaccessible),
                ctypes.byref(ptr),
            )
            if hr == 0 and ptr.value:
                try:
                    vtable = ctypes.cast(ptr, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
                    release_fn = release_proto(vtable[2])
                    release_fn(ptr)
                except Exception:
                    pass
    except Exception:
        pass


def _extract_windows_elements_uia(window_id: int, root_x: int, root_y: int, root_w: int, root_h: int, max_nodes: int = 900) -> list:
    if os.environ.get("CUA_DISABLE_WINDOWS_UIA") == "1":
        return []
    ps_exe = shutil.which("powershell") or shutil.which("pwsh")
    if not ps_exe:
        return []
    ps_script = f"""
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = $utf8NoBom
$ErrorActionPreference = 'Stop'
$deskCode = 'using System; using System.Runtime.InteropServices; public class CuaWinDesk {{ [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr OpenDesktopW(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess); [DllImport("user32.dll")] public static extern bool SetThreadDesktop(IntPtr hDesktop); [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value); }}'
Add-Type -TypeDefinition $deskCode
try {{ [void][CuaWinDesk]::SetProcessDpiAwarenessContext([IntPtr](-4)) }} catch {{}}
$hDesk = [CuaWinDesk]::OpenDesktopW("Default", 0, $false, 0x01FF)
if ($hDesk -ne [IntPtr]::Zero) {{ [void][CuaWinDesk]::SetThreadDesktop($hDesk) }}
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]{int(window_id)})
if ($null -eq $root) {{ Write-Output '[]'; exit 0 }}
$walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
$interactive = @('Button','Hyperlink','Edit','ComboBox','CheckBox','RadioButton','MenuItem','TabItem','Slider','ListItem','TreeItem','DataItem','SplitButton')
$items = @()
for ($attempt = 0; $attempt -lt 2; $attempt++) {{
    $queue = New-Object System.Collections.Queue
    $queue.Enqueue([pscustomobject]@{{ el = $root; web = $false; tab = $false; parentTiny = $false }})
    $items = @()
    $visited = 0
    $pruned = 0
    $sawDoc = $false
    while ($queue.Count -gt 0 -and $visited -lt {int(max_nodes)} -and ($visited + $pruned) -lt ({int(max_nodes)} * 4)) {{
        $cur = $queue.Dequeue()
        $el = $cur.el
        try {{
            $ct = $el.Current.ControlType.ProgrammaticName -replace '^ControlType\\.', ''
            $name = [string]$el.Current.Name
            $rect = $el.Current.BoundingRectangle
            $hasRect = (-not $rect.IsEmpty -and -not [double]::IsInfinity($rect.X) -and -not [double]::IsInfinity($rect.Y) -and -not [double]::IsNaN($rect.X))
            $isTiny = ($ct -ne 'Window' -and $ct -ne 'Document') -and ((-not $hasRect) -or $rect.Width -le 2 -or $rect.Height -le 2)
            $offWin = $hasRect -and (($rect.X + $rect.Width -le {int(root_x)}) -or ($rect.Y + $rect.Height -le {int(root_y)}) -or ($rect.X -ge ({int(root_x)} + {int(root_w)})) -or ($rect.Y -ge ({int(root_y)} + {int(root_h)})))
            if ([bool]$cur.parentTiny -and ($isTiny -or $offWin)) {{ $pruned++; continue }}
            $visited++
            if ($ct -eq 'Document') {{ $sawDoc = $true }}
            $inWeb = [bool]$cur.web -or ($ct -eq 'Document')
            $inTab = [bool]$cur.tab -or ($ct -eq 'Tab' -or $ct -eq 'TabItem')
            if ($hasRect -and $rect.Width -gt 2 -and $rect.Height -gt 2 -and ($interactive -contains $ct)) {{
                $rx = [int]([Math]::Round($rect.X) - {int(root_x)})
                $ry = [int]([Math]::Round($rect.Y) - {int(root_y)})
                $rw = [int][Math]::Round($rect.Width)
                $rh = [int][Math]::Round($rect.Height)
                if (($rx + $rw -gt 0) -and ($ry + $rh -gt 0) -and ($rx -lt {int(root_w)}) -and ($ry -lt {int(root_h)})) {{
                    $val = ''
                    $vp = $null
                    if ($el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp)) {{
                        $val = [string]$vp.Current.Value
                        if ($val.Length -gt 160) {{ $val = $val.Substring(0, 160) }}
                    }}
                    $rid = ($el.GetRuntimeId() -join '.')
                    $bx0 = $rx; $by0 = $ry; $bw0 = $rw; $bh0 = $rh
                    if ($bx0 -lt 0) {{ $bw0 = $bw0 + $bx0; $bx0 = 0 }}
                    if ($by0 -lt 0) {{ $bh0 = $bh0 + $by0; $by0 = 0 }}
                    if (($bx0 + $bw0) -gt {int(root_w)}) {{ $bw0 = {int(root_w)} - $bx0 }}
                    if (($by0 + $bh0) -gt {int(root_h)}) {{ $bh0 = {int(root_h)} - $by0 }}
                    if ($bw0 -lt 4 -or $bh0 -lt 4) {{ continue }}
                    $items += [pscustomobject]@{{
                        role = [string]$ct
                        label = [string]$name.Replace([string][char]0x200B, '').Trim()
                        value = [string]$val.Trim()
                        bounds = @([int]$bx0, [int]$by0, [int]$bw0, [int]$bh0)
                        enabled = [bool]$el.Current.IsEnabled
                        hwnd = [int]$el.Current.NativeWindowHandle
                        runtime_id = [string]$rid
                        in_web_content = [bool]$inWeb
                        is_tab_chrome = [bool]$inTab
                    }}
                }}
            }}
            $child = $walker.GetFirstChild($el)
            $cCount = 0
            while ($null -ne $child -and $cCount -lt 80 -and ($queue.Count + $visited) -lt ({int(max_nodes)} * 2)) {{
                $queue.Enqueue([pscustomobject]@{{ el = $child; web = $inWeb; tab = $inTab; parentTiny = $isTiny }})
                $child = $walker.GetNextSibling($child)
                $cCount++
            }}
        }} catch {{}}
    }}
    if ($visited -ge 20 -or $sawDoc -or $items.Count -gt 4 -or $attempt -eq 1) {{
        break
    }}
    Start-Sleep -Milliseconds 220
}}
if ($items.Count -eq 0) {{
    Write-Output '[]'
}} else {{
    ConvertTo-Json -InputObject @($items) -Compress -Depth 4
}}
"""
    try:
        res = subprocess.run(
            [ps_exe, "-NoProfile", "-NonInteractive", "-Command", ps_script],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=7.0,
        )
        if res.returncode != 0 or not res.stdout.strip():
            return []
        parsed = json.loads(res.stdout.strip())
        if isinstance(parsed, dict):
            parsed = [parsed]
        return parsed if isinstance(parsed, list) else []
    except Exception:
        return []


def extract_window_elements(
    window_id: int,
    max_elements: int = DEFAULT_MAX_ELEMENTS,
    query: str = None,
    include_chrome: bool = False,
    cache_dir: Path = None,
) -> list:
    attach_interactive_desktop()
    window_id = int(window_id)
    max_elements = max(1, min(MAX_ELEMENTS_LIMIT, int(max_elements)))
    plat = current_platform()

    if plat == "windows":
        cua_elems = _extract_elements_via_cua_driver(window_id, query=query, cache_dir=cache_dir)
        if cua_elems:
            return _filter_and_prioritize_elements(cua_elems, max_elements, query=query, include_chrome=include_chrome)

        user32 = ctypes.windll.user32
        root_hwnd = ctypes.wintypes.HWND(window_id)
        if not user32.IsWindow(root_hwnd):
            raise ValueError(f"Window {window_id} does not exist")
        geom = _windows_visible_rect(user32, root_hwnd)
        if geom is None:
            raise ValueError("GetWindowRect failed")
        root_x, root_y, root_w, root_h, _, _, _, _ = geom

        raw_children = []
        enum_proc = _WIN_CALLBACK(ctypes.wintypes.BOOL, ctypes.wintypes.HWND, ctypes.wintypes.LPARAM)

        def child_cb(child_hwnd, _):
            if len(raw_children) >= MAX_ELEMENTS_LIMIT:
                return False
            if not child_hwnd or not user32.IsWindowVisible(child_hwnd):
                return True
            rect = RECT()
            if not user32.GetWindowRect(child_hwnd, ctypes.byref(rect)):
                return True
            w = int(rect.right - rect.left)
            h = int(rect.bottom - rect.top)
            if w <= 2 or h <= 2:
                return True
            rel_x = int(rect.left) - root_x
            rel_y = int(rect.top) - root_y
            if rel_x + w <= 0 or rel_y + h <= 0 or rel_x >= root_w or rel_y >= root_h:
                return True
            cls_buf = ctypes.create_unicode_buffer(128)
            user32.GetClassNameW(child_hwnd, cls_buf, 128)
            role = cls_buf.value.strip() or "Control"
            txt_len = int(user32.SendMessageW(child_hwnd, WM_GETTEXTLENGTH, 0, 0))
            label = ""
            if 0 < txt_len <= 512:
                txt_buf = ctypes.create_unicode_buffer(txt_len + 2)
                user32.SendMessageW(child_hwnd, WM_GETTEXT, txt_len + 1, ctypes.byref(txt_buf))
                label = txt_buf.value.strip()
            ctrl_id = int(user32.GetDlgCtrlID(child_hwnd) or 0) if hasattr(user32, "GetDlgCtrlID") else 0
            raw_children.append(
                {
                    "hwnd": int(child_hwnd),
                    "control_id": ctrl_id,
                    "role": role,
                    "label": label,
                    "value": "",
                    "bounds": [max(0, rel_x), max(0, rel_y), w, h],
                    "enabled": bool(user32.IsWindowEnabled(child_hwnd)),
                }
            )
            return True

        user32.EnumChildWindows(root_hwnd, enum_proc(child_cb), 0)
        root_cls_buf = ctypes.create_unicode_buffer(128)
        user32.GetClassNameW(root_hwnd, root_cls_buf, 128)
        root_cls = root_cls_buf.value.strip()
        needs_uia = (
            root_cls in MODERN_WINDOWS_RENDER_CLASSES
            or root_cls.startswith("HwndWrapper[")
            or any(item.get("role") in MODERN_WINDOWS_RENDER_CLASSES for item in raw_children)
            or len(raw_children) == 0
        )
        if needs_uia:
            _wake_windows_accessibility(window_id, [item.get("hwnd", 0) for item in raw_children])
            uia_elems = _extract_windows_elements_uia(window_id, root_x, root_y, root_w, root_h)
            non_render_children = [c for c in raw_children if c.get("role") not in MODERN_WINDOWS_RENDER_CLASSES]
            if uia_elems:
                raw_children = uia_elems + non_render_children
            else:
                raw_children = [c for c in raw_children if c.get("role") != "Intermediate D3D Window"]
        return _filter_and_prioritize_elements(raw_children, max_elements, query=query, include_chrome=include_chrome)

    if plat == "macos":
        win_meta = None
        for candidate in list_windows():
            if int(candidate.get("window_id", 0)) == window_id or int(candidate.get("pid", 0)) == window_id:
                win_meta = candidate
                if int(candidate.get("window_id", 0)) == window_id:
                    break
        pid = int(win_meta.get("pid", window_id)) if win_meta else window_id
        cua_elems = _extract_elements_via_cua_driver(window_id, pid=pid, query=query, cache_dir=cache_dir)
        filtered_cua = (
            _filter_and_prioritize_elements(cua_elems, max_elements, query=query, include_chrome=include_chrome)
            if cua_elems is not None
            else None
        )
        sparse_cua = filtered_cua is None or (len(filtered_cua) == 0 if query else len(filtered_cua) < 12)
        if not sparse_cua or win_meta is None:
            return filtered_cua or []
        win_x, win_y, win_w, win_h = [int(v) for v in win_meta.get("bounds", [0, 0, 0, 0])]
        try:
            native_elems = _extract_macos_elements_native_ax(pid, win_x, win_y, win_w, win_h)
        except Exception:
            native_elems = []
        filtered_native = _filter_and_prioritize_elements(native_elems, max_elements, query=query, include_chrome=include_chrome)
        if filtered_cua is not None and len(filtered_cua) >= len(filtered_native):
            return filtered_cua
        return filtered_native

    cua_elems = _extract_elements_via_cua_driver(window_id, query=query, cache_dir=cache_dir)
    if cua_elems is not None:
        return _filter_and_prioritize_elements(cua_elems, max_elements, query=query, include_chrome=include_chrome)
    return []


_ORIG_EXTRACT_WINDOW_ELEMENTS = extract_window_elements


def _extract_elements_safe(
    window_id: int,
    max_elements: int = DEFAULT_MAX_ELEMENTS,
    query: str = None,
    include_chrome: bool = False,
    cache_dir: Path = None,
) -> list:
    sig_kwargs = {}
    if query is not None:
        sig_kwargs["query"] = query
    if include_chrome:
        sig_kwargs["include_chrome"] = include_chrome
    if cache_dir is not None:
        sig_kwargs["cache_dir"] = cache_dir
    try:
        return extract_window_elements(window_id, max_elements=max_elements, **sig_kwargs)
    except TypeError:
        try:
            return extract_window_elements(window_id, max_elements=max_elements)
        except TypeError:
            return extract_window_elements(window_id)


def _role_matches(elem_role: str, wanted_role: str) -> bool:
    if not wanted_role:
        return True
    er = str(elem_role or "").strip().lower()
    wr = str(wanted_role or "").strip().lower()
    if er == wr or wr in er:
        return True
    aliases = ROLE_MATCH_ALIASES.get(wr)
    return bool(aliases and er in aliases)


def _score_query_match(elem: dict, q_norm: str, role: str = None, exact: bool = False):
    if not isinstance(elem, dict) or not _role_matches(elem.get("role", ""), role):
        return None
    label = str(elem.get("label") or "").strip().lower()
    val = str(elem.get("value") or "").strip().lower()
    if exact:
        return 0 if (label == q_norm or val == q_norm) else None
    if label == q_norm:
        return 0
    if val == q_norm:
        return 1
    if label.startswith(q_norm):
        return 2
    if re.search(rf"(?<![a-z0-9]){re.escape(q_norm)}(?![a-z0-9])", label):
        return 3
    if q_norm in label:
        return 4
    if q_norm in val:
        return 5
    return None


def resolve_element_from_snapshot_or_live(window_id: int, element_ref, cache_dir: Path = None) -> dict:
    ref = _validate_element_ref(element_ref)
    snap = load_window_snapshot(window_id, cache_dir)
    elements = snap.get("elements") if isinstance(snap, dict) else None
    if isinstance(elements, list):
        if isinstance(ref, int):
            for elem in elements:
                if isinstance(elem, dict) and int(elem.get("index", 0)) == ref:
                    return elem
        else:
            for elem in elements:
                if isinstance(elem, dict) and elem.get("element_token") == ref:
                    return elem
    min_elems = max(DEFAULT_MAX_ELEMENTS, ref) if isinstance(ref, int) else MAX_ELEMENTS_LIMIT
    live_elements = _extract_elements_safe(window_id, max_elements=min_elems, cache_dir=cache_dir)
    save_window_snapshot(window_id, {"window_id": int(window_id), "elements": live_elements}, cache_dir)
    for elem in live_elements:
        if (isinstance(ref, int) and int(elem.get("index", 0)) == ref) or (
            isinstance(ref, str) and elem.get("element_token") == ref
        ):
            return elem
    raise ValueError(f"Element {ref!r} not found in window {window_id}")


def resolve_element_by_query(
    window_id: int,
    query: str,
    role: str = None,
    exact: bool = False,
    nth: int = 0,
    wait_ms: int = None,
    cache_dir: Path = None,
) -> dict:
    q_norm = str(query or "").strip().lower()
    if not q_norm:
        raise ValueError("query selector requires a non-empty query string")
    nth = max(0, int(nth or 0))
    if wait_ms is not None:
        eff_wait_ms = max(0, int(wait_ms))
    elif extract_window_elements is _ORIG_EXTRACT_WINDOW_ELEMENTS:
        eff_wait_ms = 1500
    else:
        eff_wait_ms = 0
    deadline = time.monotonic() + (eff_wait_ms / 1000.0)
    poll_dt = 0.14 if current_platform() == "windows" else 0.10
    while True:
        live_elements = _extract_elements_safe(window_id, max_elements=MAX_ELEMENTS_LIMIT, cache_dir=cache_dir)
        scored = []
        for elem in live_elements:
            score = _score_query_match(elem, q_norm, role=role, exact=exact)
            if score is not None:
                scored.append((score, int(elem.get("index", 0)), elem))
        if len(scored) > nth:
            scored.sort(key=lambda item: (item[0], item[1]))
            save_window_snapshot(window_id, {"window_id": int(window_id), "elements": live_elements}, cache_dir)
            return scored[nth][2]
        if eff_wait_ms <= 0 or time.monotonic() >= deadline:
            break
        time.sleep(min(poll_dt, max(0.01, deadline - time.monotonic())))
    role_desc = f", role={role!r}" if role else ""
    raise ValueError(f"Element matching query={query!r}{role_desc} (nth={nth}) not found in window {window_id}")


def wait_for_window_ready(
    window_id: int,
    ms: int = 2500,
    query: str = None,
    role: str = None,
    exact: bool = False,
    cache_dir: Path = None,
) -> dict:
    deadline = time.monotonic() + max(0.05, float(ms) / 1000.0)
    poll_dt = 0.14 if current_platform() == "windows" else 0.10
    q_norm = query.strip().lower() if isinstance(query, str) and query.strip() else None
    prev_sigs = None
    stable_hits = 0
    last_elems = []
    ready = False
    while True:
        elems = _extract_elements_safe(window_id, max_elements=DEFAULT_MAX_ELEMENTS, cache_dir=cache_dir)
        sigs = [element_signature(e) for e in elems]
        q_ok = True if q_norm is None else any(_score_query_match(e, q_norm, role=role, exact=exact) is not None for e in elems)
        if q_ok and prev_sigs is not None and sigs == prev_sigs and (len(elems) > 0 or stable_hits >= 1):
            last_elems = elems
            ready = True
            break
        if sigs == prev_sigs:
            stable_hits += 1
        else:
            stable_hits = 0
        prev_sigs = sigs
        last_elems = elems
        if time.monotonic() >= deadline:
            break
        time.sleep(min(poll_dt, max(0.01, deadline - time.monotonic())))
    save_window_snapshot(window_id, {"window_id": int(window_id), "elements": last_elems}, cache_dir)
    return {"ready": ready, "element_count": len(last_elems), "elements": last_elems}


def prepare_output_file(path, overwrite: bool = False):
    target = Path(path).expanduser()
    if target.is_symlink():
        raise ValueError("Output path must not be a symlink")
    if target.exists():
        if not overwrite:
            raise ValueError("Output file must not already exist")
        if not target.is_file():
            raise ValueError("Output path must be a regular file")
    if not target.parent.is_dir():
        raise ValueError("Output file parent directory must exist")
    return target.resolve()


def sweep_validation_dir(directory, *, create: bool = False, remove_empty_dir: bool = False, exclude_paths=None) -> dict:
    if directory is None or not str(directory).strip():
        raise ValueError("Validation directory path must be non-empty")
    raw = Path(directory).expanduser()
    if raw.is_symlink():
        raise ValueError("Refusing to sweep symlinked validation directory")
    is_macos_system_tmp_parent = (
        sys.platform == "darwin"
        and str(raw.parent) in {"/tmp", "/var/tmp"}
        and raw.parent.resolve(strict=False) in {Path("/private/tmp"), Path("/private/var/tmp")}
    )
    if (
        raw.parent.is_symlink()
        and not is_macos_system_tmp_parent
        and raw.parent.name.lower() in {".tmp", "tmp", "temp", "scratch"}
    ):
        raise ValueError("Refusing to sweep through symlinked temporary parent")
    resolved = raw.resolve(strict=False)
    home_resolved = Path.home().expanduser().resolve(strict=False)
    cwd_resolved = Path.cwd().resolve(strict=False)
    temp_root = Path(tempfile.gettempdir()).expanduser().resolve(strict=False)
    if resolved in {Path(resolved.anchor), home_resolved, cwd_resolved} or resolved.parent == resolved:
        raise ValueError(f"Refusing to sweep protected directory: {resolved}")
    leaf = resolved.name.lower()
    parent_name = resolved.parent.name.lower()
    explicit_leaf = leaf in {".tmp-validation", "cua-validation"}
    scoped_validation_leaf = (
        leaf == "validation" or leaf.endswith(("-validation", "_validation"))
    ) and (parent_name in {".tmp", "tmp", "temp", "scratch"} or resolved.parent == temp_root)
    if not (explicit_leaf or scoped_validation_leaf):
        raise ValueError(
            "Validation sweep directory must be .tmp/validation (or <temp>/<name>-validation / .tmp-validation)"
        )
    if (resolved / ".git").exists():
        raise ValueError("Refusing to sweep directory containing .git")
    excluded_resolved = set()
    for ex in exclude_paths or []:
        if ex is not None and str(ex).strip() and str(ex).strip() != "-":
            try:
                excluded_resolved.add(Path(ex).expanduser().resolve(strict=False))
            except OSError:
                pass
    removed = []
    if resolved.exists():
        if not resolved.is_dir():
            raise ValueError(f"Validation sweep path is not a directory: {resolved}")
        candidates = []
        subdirs = []

        def _collect_sweep_entries(dir_path: Path, rel_prefix: str = ""):
            with os.scandir(dir_path) as entries:
                for dent in entries:
                    if dent.is_symlink():
                        continue
                    rel_name = f"{rel_prefix}/{dent.name}" if rel_prefix else dent.name
                    entry_path = Path(dent.path)
                    if dent.is_dir(follow_symlinks=False):
                        if dent.name == ".git":
                            continue
                        _collect_sweep_entries(entry_path, rel_name)
                        subdirs.append(entry_path)
                    elif (
                        dent.is_file(follow_symlinks=False)
                        and Path(dent.name).suffix.lower() in VALIDATION_ARTIFACT_SUFFIXES
                        and entry_path.resolve(strict=False) not in excluded_resolved
                    ):
                        candidates.append((rel_name, entry_path))

        _collect_sweep_entries(resolved)
        for name, file_path in sorted(candidates, key=lambda item: item[0]):
            file_path.unlink()
            removed.append(name)
        for sub_path in subdirs:
            try:
                with os.scandir(sub_path) as sub_entries:
                    if next(sub_entries, None) is None:
                        sub_path.rmdir()
            except OSError:
                pass
        if remove_empty_dir and not create:
            try:
                with os.scandir(resolved) as rem_entries:
                    dir_empty = next(rem_entries, None) is None
                if dir_empty:
                    resolved.rmdir()
                    if parent_name == ".tmp" and resolved.parent.is_dir() and not resolved.parent.is_symlink():
                        with os.scandir(resolved.parent) as par_entries:
                            parent_empty = next(par_entries, None) is None
                        if parent_empty:
                            resolved.parent.rmdir()
            except OSError:
                pass
    elif create:
        resolved.mkdir(parents=True, exist_ok=True)
    return {
        "directory": str(resolved),
        "removed_count": len(removed),
        "removed": removed,
        "exists": resolved.exists(),
    }


def _capture_window_image(window_id: int) -> Image.Image:
    attach_interactive_desktop()
    window_id = int(window_id)
    if window_id <= 0:
        raise ValueError("window_id must be a positive integer")
    plat = current_platform()
    if plat == "windows":
        user32 = ctypes.windll.user32
        gdi32 = ctypes.windll.gdi32
        hwnd = ctypes.wintypes.HWND(window_id)
        if not user32.IsWindow(hwnd):
            raise ValueError(f"Window {window_id} does not exist")
        if user32.IsIconic(hwnd):
            raise ValueError("Target window is minimized to the taskbar; keep it open behind the active window so GPU rendering remains active")
        geom = _windows_visible_rect(user32, hwnd)
        if geom is None:
            raise ValueError("GetWindowRect failed")
        _, _, vis_w, vis_h, crop_x, crop_y, width, height = geom
        if min(width, height) <= 0 or width * height > MAX_WINDOW_PIXELS:
            raise ValueError("Window dimensions are invalid or exceed the 16 million pixel limit")
        wnd_dc = user32.GetWindowDC(hwnd)
        if not wnd_dc:
            raise ValueError("GetWindowDC failed")
        mem_dc = gdi32.CreateCompatibleDC(wnd_dc)
        bitmap = gdi32.CreateCompatibleBitmap(wnd_dc, width, height) if mem_dc else 0
        old_obj = gdi32.SelectObject(mem_dc, bitmap) if bitmap else 0
        try:
            if not mem_dc or not bitmap:
                raise ValueError("Failed to allocate GDI capture surface")
            ok = user32.PrintWindow(hwnd, mem_dc, PW_RENDERFULLCONTENT)
            if not ok:
                ok = user32.PrintWindow(hwnd, mem_dc, 0)
            if not ok:
                raise ValueError("PrintWindow failed for the target window")
            header = BITMAPINFOHEADER()
            header.biSize = ctypes.sizeof(BITMAPINFOHEADER)
            header.biWidth = width
            header.biHeight = -height
            header.biPlanes = 1
            header.biBitCount = 32
            header.biCompression = 0
            buffer = ctypes.create_string_buffer(width * height * 4)
            lines = gdi32.GetDIBits(mem_dc, bitmap, 0, height, buffer, ctypes.byref(header), 0)
            if lines != height:
                raise ValueError("GetDIBits failed to read window bitmap")
            img = Image.frombytes("RGBA", (width, height), memoryview(buffer).cast("B"), "raw", "BGRA", 0, 1)
            if (crop_x > 0 or crop_y > 0 or vis_w < width or vis_h < height) and vis_w > 0 and vis_h > 0:
                img = img.crop((crop_x, crop_y, min(width, crop_x + vis_w), min(height, crop_y + vis_h)))
            return img
        finally:
            if old_obj and mem_dc:
                gdi32.SelectObject(mem_dc, old_obj)
            if bitmap:
                gdi32.DeleteObject(bitmap)
            if mem_dc:
                gdi32.DeleteDC(mem_dc)
            user32.ReleaseDC(hwnd, wnd_dc)
    with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tmp:
        tmp_path = Path(tmp.name)
    try:
        if plat == "macos":
            subprocess.run(["/usr/sbin/screencapture", "-x", "-o", "-l", str(window_id), str(tmp_path)], capture_output=True, timeout=10, check=True)
        else:
            executable = shutil.which("import")
            if not executable:
                raise ValueError("Background window capture on Linux requires ImageMagick import")
            subprocess.run([executable, "-silent", "-window", str(window_id), str(tmp_path)], capture_output=True, timeout=10, check=True)
        with Image.open(tmp_path) as image:
            width, height = image.size
            if min(width, height) <= 0 or width * height > MAX_WINDOW_PIXELS:
                raise ValueError("Window dimensions are invalid or exceed the 16 million pixel limit")
            return image.convert("RGBA")
    finally:
        tmp_path.unlink(missing_ok=True)


def capture_window(window_id, output_path, overwrite: bool = False):
    attach_interactive_desktop()
    window_id = int(window_id)
    if window_id <= 0:
        raise ValueError("window_id must be a positive integer")
    destination = prepare_output_file(output_path, overwrite=overwrite)
    focus_before = get_foreground_window()
    image = _capture_window_image(window_id)
    width, height = image.size
    with destination.open("wb" if overwrite else "xb") as handle:
        image.save(handle, format="PNG")
    focus_after = get_foreground_window()
    return {
        "window_id": window_id,
        "output": str(destination),
        "size": [width, height],
        "focus_preserved": focus_before == focus_after,
    }


def inspect_window(
    window_id: int,
    output_path: Path = None,
    mode: str = "som",
    max_elements: int = DEFAULT_MAX_ELEMENTS,
    disable_diff: bool = False,
    cache_dir: Path = None,
    query: str = None,
    include_chrome: bool = False,
    grid: bool = False,
    no_grid: bool = False,
    sweep_dir: Path = None,
    actions: list = None,
    overwrite: bool = False,
    exclude_sweep_paths=None,
    wait_ready_ms: int = 0,
) -> dict:
    attach_interactive_desktop()
    window_id = int(window_id)
    if window_id <= 0:
        raise ValueError("window_id must be a positive integer")
    if mode not in {"som", "ax", "vision"}:
        raise ValueError("mode must be som, ax, or vision")
    if type(max_elements) is not int or not 1 <= max_elements <= MAX_ELEMENTS_LIMIT:
        raise ValueError(f"max_elements must be an integer between 1 and {MAX_ELEMENTS_LIMIT}")
    validated_scout = validate_actions(actions) if actions is not None else None
    sweep_info = (
        sweep_validation_dir(sweep_dir, create=True, remove_empty_dir=False, exclude_paths=exclude_sweep_paths)
        if sweep_dir is not None
        else None
    )

    def _query_elements():
        if mode == "vision":
            return []
        return _extract_elements_safe(
            window_id,
            max_elements=max_elements,
            query=query,
            include_chrome=include_chrome,
            cache_dir=cache_dir,
        )

    focus_before = get_foreground_window()
    target_focus_id = _window_focus_id(window_id)
    prev_snapshot = None if disable_diff else load_window_snapshot(window_id, cache_dir)
    prev_elements = prev_snapshot.get("elements") if isinstance(prev_snapshot, dict) else None

    if validated_scout is not None:
        if output_path is None:
            raise ValueError("inspect-window with scout actions requires --output for the consolidated scout contact sheet")
        scout_tiles = []
        used_grid = False

        def _capture_annotated_tile(caption: str):
            nonlocal used_grid
            cur_elems = _query_elements()
            if mode != "vision":
                save_window_snapshot(window_id, {"window_id": window_id, "elements": cur_elems}, cache_dir)
            with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tmp:
                tmp_png = Path(tmp.name)
            tmp_png.unlink(missing_ok=True)
            try:
                cap_meta = capture_window(window_id, tmp_png)
                scale = _window_backing_scale(window_id, cap_meta.get("size"))
                if mode == "som" and cur_elems:
                    render_som_overlay(tmp_png, cur_elems, scale=scale)
                if grid or (not no_grid and len(cur_elems) == 0):
                    render_coordinate_grid_overlay(tmp_png, scale=scale)
                    used_grid = True
                with Image.open(tmp_png) as annotated_img:
                    tile_img = annotated_img.convert("RGBA")
            finally:
                tmp_png.unlink(missing_ok=True)
            scout_tiles.append((tile_img, caption))
            return cur_elems

        elements = _capture_annotated_tile("00  Initial state")
        is_live_win_scout = (
            current_platform() == "windows"
            and hasattr(ctypes, "windll")
            and isinstance(getattr(ctypes.windll, "user32", None), getattr(ctypes, "WinDLL", object))
            and bool(ctypes.windll.user32.IsWindow(ctypes.wintypes.HWND(window_id)))
            and getattr(dispatch_window_action, "__name__", "") == "dispatch_window_action"
        )
        prev_scout_raw = _capture_window_image(window_id) if is_live_win_scout else None
        for idx, step in enumerate(validated_scout, start=1):
            if cache_dir is None:
                dispatch_window_action(window_id, step)
            else:
                dispatch_window_action(window_id, step, cache_dir=cache_dir)
            if focus_before and focus_before != target_focus_id and get_foreground_window() == target_focus_id:
                restore_foreground_window(focus_before)
            if step["type"] not in {"wait_ms", "wait_ready"}:
                if is_live_win_scout:
                    time.sleep(0.11)
                    try:
                        cur_scout_raw = _capture_window_image(window_id)
                        if (
                            prev_scout_raw is not None
                            and (step["type"] in {"scroll", "drag"} or (step["type"] == "click" and "element" not in step and "query" not in step))
                            and get_idle_ms() >= 400
                        ):
                            roi_b = _action_roi_box(window_id, step, cur_scout_raw.size, cache_dir)
                            f_pct, r_pct = _compute_frame_and_roi_diff_pct(prev_scout_raw, cur_scout_raw, roi_b)
                            e_pct = r_pct if r_pct is not None else f_pct
                            hop_thresh = 2.0 if step["type"] == "click" else 0.15
                            if e_pct < hop_thresh and f_pct < 12.0 and _windows_cursor_micro_hop(window_id, step, cache_dir=cache_dir):
                                time.sleep(0.11)
                                cur_scout_raw = _capture_window_image(window_id)
                        prev_scout_raw = cur_scout_raw
                    except Exception:
                        pass
                elements = _capture_annotated_tile(f"Step {idx:02d}: {_step_summary_label(step)}")
            elif idx == len(validated_scout):
                elements = _capture_annotated_tile(f"Step {idx:02d}: after wait {step['ms']}ms")

        sheet_meta = render_contact_sheet(
            scout_tiles,
            Path(output_path),
            tile_size=(960, 540) if used_grid else (640, 360),
            overwrite=overwrite,
        )
        diff = compute_element_diff(prev_elements, elements) if mode != "vision" else None
        capture_info = {
            "window_id": window_id,
            "output": sheet_meta["output"],
            "size": sheet_meta["size"],
            "scout_frames": sheet_meta["frames"],
            "coordinate_grid": used_grid,
            "focus_preserved": focus_before == get_foreground_window(),
        }
    else:
        if wait_ready_ms and int(wait_ready_ms) > 0 and mode != "vision":
            wait_for_window_ready(window_id, ms=int(wait_ready_ms), query=query, cache_dir=cache_dir)
        elements = _query_elements()
        diff = compute_element_diff(prev_elements, elements) if mode != "vision" else None
        if mode != "vision":
            save_window_snapshot(window_id, {"window_id": window_id, "elements": elements}, cache_dir)
        capture_info = None
        if output_path is not None and mode in {"som", "vision"}:
            capture_info = capture_window(window_id, output_path, overwrite=True) if overwrite else capture_window(window_id, output_path)
            scale = _window_backing_scale(window_id, capture_info.get("size"))
            if mode == "som" and elements:
                render_som_overlay(Path(capture_info["output"]), elements, scale=scale)
            if grid or (not no_grid and len(elements) == 0):
                render_coordinate_grid_overlay(Path(capture_info["output"]), scale=scale)
                capture_info["coordinate_grid"] = True

    focus_after = get_foreground_window()
    result = {
        "window_id": window_id,
        "mode": mode,
        "element_count": len(elements),
        "elements": elements,
        "diff": diff,
        "capture": capture_info,
        "focus_preserved": focus_before == focus_after,
    }
    if sweep_info is not None:
        result["swept_validation"] = sweep_info
    return result


def _read_clipboard_text():
    plat = current_platform()
    try:
        if plat == "windows":
            attach_interactive_desktop()
            user32 = ctypes.windll.user32
            kernel32 = ctypes.windll.kernel32
            user32.OpenClipboard.argtypes = [ctypes.wintypes.HWND]
            user32.OpenClipboard.restype = ctypes.wintypes.BOOL
            user32.GetClipboardData.argtypes = [ctypes.c_uint]
            user32.GetClipboardData.restype = ctypes.c_void_p
            user32.CloseClipboard.argtypes = []
            user32.CloseClipboard.restype = ctypes.wintypes.BOOL
            if not user32.OpenClipboard(None):
                return None
            try:
                handle = user32.GetClipboardData(13)  # CF_UNICODETEXT = 13
                if not handle:
                    return None
                kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
                kernel32.GlobalLock.restype = ctypes.c_void_p
                kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
                kernel32.GlobalUnlock.restype = ctypes.wintypes.BOOL
                ptr = kernel32.GlobalLock(handle)
                if not ptr:
                    return None
                try:
                    return ctypes.wstring_at(ptr)
                finally:
                    kernel32.GlobalUnlock(handle)
            finally:
                user32.CloseClipboard()
        if plat == "macos" and Path("/usr/bin/pbpaste").is_file():
            res = subprocess.run(["/usr/bin/pbpaste"], capture_output=True, text=True, timeout=2)
            return res.stdout if res.returncode == 0 else None
        if plat == "linux":
            xclip = shutil.which("xclip")
            if xclip:
                res = subprocess.run([xclip, "-selection", "clipboard", "-o"], capture_output=True, text=True, timeout=2)
                return res.stdout if res.returncode == 0 else None
    except Exception:
        pass
    return None


def _write_clipboard_text(value: str) -> bool:
    plat = current_platform()
    try:
        if plat == "windows":
            attach_interactive_desktop()
            user32 = ctypes.windll.user32
            kernel32 = ctypes.windll.kernel32
            user32.OpenClipboard.argtypes = [ctypes.wintypes.HWND]
            user32.OpenClipboard.restype = ctypes.wintypes.BOOL
            user32.EmptyClipboard.argtypes = []
            user32.EmptyClipboard.restype = ctypes.wintypes.BOOL
            user32.SetClipboardData.argtypes = [ctypes.c_uint, ctypes.c_void_p]
            user32.SetClipboardData.restype = ctypes.c_void_p
            user32.CloseClipboard.argtypes = []
            user32.CloseClipboard.restype = ctypes.wintypes.BOOL
            if not user32.OpenClipboard(None):
                return False
            try:
                user32.EmptyClipboard()
                data = (str(value) + "\0").encode("utf-16-le")
                kernel32.GlobalAlloc.argtypes = [ctypes.c_uint, ctypes.c_size_t]
                kernel32.GlobalAlloc.restype = ctypes.c_void_p
                kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
                kernel32.GlobalLock.restype = ctypes.c_void_p
                kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
                kernel32.GlobalUnlock.restype = ctypes.wintypes.BOOL
                kernel32.GlobalFree.argtypes = [ctypes.c_void_p]
                kernel32.GlobalFree.restype = ctypes.c_void_p
                h_mem = kernel32.GlobalAlloc(0x0042, len(data))  # GMEM_MOVEABLE | GMEM_ZEROINIT
                if not h_mem:
                    return False
                ptr = kernel32.GlobalLock(h_mem)
                if not ptr:
                    kernel32.GlobalFree(h_mem)
                    return False
                try:
                    ctypes.memmove(ptr, data, len(data))
                finally:
                    kernel32.GlobalUnlock(h_mem)
                if not user32.SetClipboardData(13, h_mem):
                    kernel32.GlobalFree(h_mem)
                    return False
                return True
            finally:
                user32.CloseClipboard()
        if plat == "macos" and Path("/usr/bin/pbcopy").is_file():
            res = subprocess.run(["/usr/bin/pbcopy"], input=value, capture_output=True, text=True, timeout=2)
            return res.returncode == 0
        if plat == "linux":
            xclip = shutil.which("xclip")
            if xclip:
                res = subprocess.run([xclip, "-selection", "clipboard", "-i"], input=value, capture_output=True, text=True, timeout=2)
                return res.returncode == 0
    except Exception:
        pass
    return False


def _snapshot_clipboard():
    """Preserve all clipboard formats (images, RTF, files, text) when supported so temp writes don't clobber non-text items."""
    plat = current_platform()
    try:
        if plat == "windows":
            attach_interactive_desktop()
            user32 = ctypes.windll.user32
            kernel32 = ctypes.windll.kernel32
            user32.OpenClipboard.argtypes = [ctypes.wintypes.HWND]
            user32.OpenClipboard.restype = ctypes.wintypes.BOOL
            user32.EnumClipboardFormats.argtypes = [ctypes.c_uint]
            user32.EnumClipboardFormats.restype = ctypes.c_uint
            user32.GetClipboardData.argtypes = [ctypes.c_uint]
            user32.GetClipboardData.restype = ctypes.c_void_p
            user32.CloseClipboard.argtypes = []
            user32.CloseClipboard.restype = ctypes.wintypes.BOOL
            kernel32.GlobalSize.argtypes = [ctypes.c_void_p]
            kernel32.GlobalSize.restype = ctypes.c_size_t
            kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
            kernel32.GlobalLock.restype = ctypes.c_void_p
            kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
            kernel32.GlobalUnlock.restype = ctypes.wintypes.BOOL
            if not user32.OpenClipboard(None):
                return None
            saved: list[tuple[int, bytes]] = []
            try:
                fmt = 0
                while True:
                    fmt = int(user32.EnumClipboardFormats(fmt))
                    if fmt == 0:
                        break
                    # Skip GDI object handles (HBITMAP/HENHMETAFILE/HPALETTE) that aren't HGLOBAL buffers
                    if fmt in {2, 3, 9, 14}:
                        continue
                    handle = user32.GetClipboardData(fmt)
                    if not handle:
                        continue
                    sz = int(kernel32.GlobalSize(handle))
                    if sz <= 0 or sz > 16 * 1024 * 1024:
                        continue
                    ptr = kernel32.GlobalLock(handle)
                    if not ptr:
                        continue
                    try:
                        saved.append((fmt, ctypes.string_at(ptr, sz)))
                    finally:
                        kernel32.GlobalUnlock(handle)
            finally:
                user32.CloseClipboard()
            return ("win_formats", saved) if saved else ("text", _read_clipboard_text())
        if plat == "macos" and Path("/usr/bin/osascript").is_file():
            # Detect whether the pasteboard contains non-text data (images/files/RTF) so we avoid clobbering it
            probe = subprocess.run(
                [
                    "/usr/bin/osascript",
                    "-l",
                    "JavaScript",
                    "-e",
                    'ObjC.import("AppKit"); var pb = $.NSPasteboard.generalPasteboard; var ts = ObjC.unwrap(pb.types); JSON.stringify(ts ? ts.map(function(t){return ObjC.unwrap(t);}) : []);',
                ],
                capture_output=True,
                text=True,
                timeout=2,
            )
            if probe.returncode == 0 and probe.stdout.strip():
                types_list = json.loads(probe.stdout.strip())
                non_text = any(
                    any(k in t.lower() for k in ("tiff", "png", "jpeg", "image", "file-url", "rtf", "pdf", "html"))
                    for t in types_list
                )
                if non_text:
                    return ("macos_rich_protect", None)
    except Exception:
        pass
    return ("text", _read_clipboard_text())


def _restore_clipboard(snapshot) -> None:
    if not snapshot:
        return
    kind, payload = snapshot
    if kind == "text":
        if payload is not None:
            _write_clipboard_text(payload)
        return
    if kind == "win_formats" and payload and current_platform() == "windows":
        try:
            attach_interactive_desktop()
            user32 = ctypes.windll.user32
            kernel32 = ctypes.windll.kernel32
            user32.OpenClipboard.argtypes = [ctypes.wintypes.HWND]
            user32.OpenClipboard.restype = ctypes.wintypes.BOOL
            user32.EmptyClipboard.argtypes = []
            user32.EmptyClipboard.restype = ctypes.wintypes.BOOL
            user32.SetClipboardData.argtypes = [ctypes.c_uint, ctypes.c_void_p]
            user32.SetClipboardData.restype = ctypes.c_void_p
            user32.CloseClipboard.argtypes = []
            user32.CloseClipboard.restype = ctypes.wintypes.BOOL
            kernel32.GlobalAlloc.argtypes = [ctypes.c_uint, ctypes.c_size_t]
            kernel32.GlobalAlloc.restype = ctypes.c_void_p
            kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
            kernel32.GlobalLock.restype = ctypes.c_void_p
            kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
            kernel32.GlobalUnlock.restype = ctypes.wintypes.BOOL
            kernel32.GlobalFree.argtypes = [ctypes.c_void_p]
            kernel32.GlobalFree.restype = ctypes.c_void_p
            if not user32.OpenClipboard(None):
                return
            try:
                user32.EmptyClipboard()
                for fmt, raw_bytes in payload:
                    h_mem = kernel32.GlobalAlloc(0x0042, len(raw_bytes))
                    if not h_mem:
                        continue
                    ptr = kernel32.GlobalLock(h_mem)
                    if not ptr:
                        kernel32.GlobalFree(h_mem)
                        continue
                    try:
                        ctypes.memmove(ptr, raw_bytes, len(raw_bytes))
                    finally:
                        kernel32.GlobalUnlock(h_mem)
                    if not user32.SetClipboardData(int(fmt), h_mem):
                        kernel32.GlobalFree(h_mem)
            finally:
                user32.CloseClipboard()
        except Exception:
            pass


def _parse_key_chord(key_spec: str):
    stripped = str(key_spec).strip()
    if not stripped:
        raise ValueError("Empty key specification")
    if stripped == "+":
        return [], "+"
    if stripped.endswith("++"):
        prefix = stripped[:-2]
        parts = [p.strip().lower() for p in prefix.split("+") if p.strip()]
        if not parts:
            raise ValueError(f"Malformed key chord: {key_spec}")
        parts.append("+")
    else:
        parts = [p.strip().lower() for p in stripped.split("+")]
        if any(not p for p in parts):
            raise ValueError(f"Malformed key chord: {key_spec}")
    modifiers = []
    key_aliases = {
        "page_up": "pageup",
        "page-up": "pageup",
        "page_down": "pagedown",
        "page-down": "pagedown",
        "arrow_up": "up",
        "arrow-up": "up",
        "arrow_down": "down",
        "arrow-down": "down",
        "arrow_left": "left",
        "arrow-left": "left",
        "arrow_right": "right",
        "arrow-right": "right",
        "back_space": "backspace",
        "forward_delete": "delete",
        "forwarddelete": "delete",
    }
    key_token = key_aliases.get(parts[-1], parts[-1])
    for mod in parts[:-1]:
        if mod in {"cmd", "command", "meta", "super", "win"}:
            modifiers.append("cmd")
        elif mod in {"ctrl", "control"}:
            modifiers.append("ctrl")
        elif mod in {"alt", "option", "opt"}:
            modifiers.append("alt")
        elif mod in {"shift"}:
            modifiers.append("shift")
        else:
            raise ValueError(f"Unsupported key modifier: {mod}")
    return modifiers, key_token


def _create_macos_private_event_source(cg):
    try:
        cg.CGEventSourceCreate.argtypes = [ctypes.c_int32]
        cg.CGEventSourceCreate.restype = ctypes.c_void_p
        return cg.CGEventSourceCreate(-1)
    except Exception:
        return None


def _post_macos_key_to_pid(pid: int, key_code: int, modifiers: list = None) -> bool:
    try:
        cg_path = ctypes.util.find_library("CoreGraphics") or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
        cf_path = ctypes.util.find_library("CoreFoundation") or "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
        cg = ctypes.CDLL(cg_path)
        cf = ctypes.CDLL(cf_path)
        if not hasattr(cg, "CGEventPostToPid"):
            return False
        cg.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
        cg.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
        cg.CGEventSetFlags.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
        cg.CGEventSetFlags.restype = None
        cg.CGEventPostToPid.argtypes = [ctypes.c_int32, ctypes.c_void_p]
        cg.CGEventPostToPid.restype = None
        cf.CFRelease.argtypes = [ctypes.c_void_p]
        cf.CFRelease.restype = None

        flags = 0
        for mod in modifiers or []:
            if mod == "cmd":
                flags |= 0x100000
            elif mod == "shift":
                flags |= 0x020000
            elif mod == "alt":
                flags |= 0x080000
            elif mod == "ctrl":
                flags |= 0x040000

        src = _create_macos_private_event_source(cg)
        down_ev = cg.CGEventCreateKeyboardEvent(src, int(key_code), True)
        up_ev = cg.CGEventCreateKeyboardEvent(src, int(key_code), False)
        if not down_ev or not up_ev:
            if down_ev:
                cf.CFRelease(down_ev)
            if up_ev:
                cf.CFRelease(up_ev)
            if src:
                cf.CFRelease(src)
            return False
        try:
            if flags:
                cg.CGEventSetFlags(down_ev, flags)
                cg.CGEventSetFlags(up_ev, flags)
            _stamp_macos_event_timestamp(cg, down_ev)
            cg.CGEventPostToPid(int(pid), down_ev)
            _stamp_macos_event_timestamp(cg, up_ev)
            cg.CGEventPostToPid(int(pid), up_ev)
            return True
        finally:
            cf.CFRelease(down_ev)
            cf.CFRelease(up_ev)
            if src:
                cf.CFRelease(src)
    except Exception:
        return False


def _post_macos_text_to_pid(pid: int, text: str) -> bool:
    """Post Unicode text directly to target pid via CoreGraphics without touching global focus."""
    if not pid or int(pid) <= 0:
        return False
    value = str(text or "")
    if not value:
        return True
    try:
        cg_path = ctypes.util.find_library("CoreGraphics") or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
        cf_path = ctypes.util.find_library("CoreFoundation") or "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
        cg = ctypes.CDLL(cg_path)
        cf = ctypes.CDLL(cf_path)
        if not hasattr(cg, "CGEventPostToPid") or not hasattr(cg, "CGEventKeyboardSetUnicodeString"):
            return False
        cg.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
        cg.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
        cg.CGEventKeyboardSetUnicodeString.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_uint16)]
        cg.CGEventKeyboardSetUnicodeString.restype = None
        cg.CGEventPostToPid.argtypes = [ctypes.c_int32, ctypes.c_void_p]
        cg.CGEventPostToPid.restype = None
        cf.CFRelease.argtypes = [ctypes.c_void_p]
        cf.CFRelease.restype = None

        utf16_bytes = value.encode("utf-16-le")
        units = [int.from_bytes(utf16_bytes[i : i + 2], "little") for i in range(0, len(utf16_bytes), 2)]
        src = _create_macos_private_event_source(cg)
        try:
            for idx in range(0, len(units), 16):
                chunk = units[idx : idx + 16]
                arr = (ctypes.c_uint16 * len(chunk))(*chunk)
                down_ev = cg.CGEventCreateKeyboardEvent(src, 0, True)
                up_ev = cg.CGEventCreateKeyboardEvent(src, 0, False)
                if not down_ev or not up_ev:
                    if down_ev:
                        cf.CFRelease(down_ev)
                    if up_ev:
                        cf.CFRelease(up_ev)
                    return False
                try:
                    cg.CGEventKeyboardSetUnicodeString(down_ev, len(chunk), arr)
                    cg.CGEventKeyboardSetUnicodeString(up_ev, len(chunk), arr)
                    _stamp_macos_event_timestamp(cg, down_ev)
                    cg.CGEventPostToPid(int(pid), down_ev)
                    _stamp_macos_event_timestamp(cg, up_ev)
                    cg.CGEventPostToPid(int(pid), up_ev)
                finally:
                    cf.CFRelease(down_ev)
                    cf.CFRelease(up_ev)
            return True
        finally:
            if src:
                cf.CFRelease(src)
    except Exception:
        return False


def _perform_macos_native_ax_action(pid: int, window_id: int, target_elem: dict, kind: str, value: str = None, action_name: str = None) -> bool:
    if not isinstance(target_elem, dict) or not isinstance(target_elem.get("bounds"), list) or len(target_elem["bounds"]) != 4:
        return False
    try:
        win_x, win_y = _window_origin(window_id)
        tx, ty, tw, th = [int(v) for v in target_elem["bounds"]]
        target_role = str(target_elem.get("role") or "")
        h = _load_macos_ax_cf()
        ax = h["ax"]
        cf = h["cf"]
        copy_attr = h["copy_attr"]
        get_str_attr = h["get_str_attr"]
        get_abs_bounds = h["get_abs_bounds"]

        app_ref = ax.AXUIElementCreateApplication(int(pid))
        if not app_ref:
            h["release_cache"]()
            return False

        def _apply_ax(node) -> bool:
            if kind == "set_value" and value is not None:
                try:
                    k_true = ctypes.c_void_p.in_dll(cf, "kCFBooleanTrue").value
                    if k_true:
                        ax.AXUIElementSetAttributeValue(node, h["cf_str"]("AXFocused"), k_true)
                except Exception:
                    pass
                val_cf = cf.CFStringCreateWithCString(None, str(value).encode("utf-8"), h["k_utf8"])
                if val_cf:
                    try:
                        return ax.AXUIElementSetAttributeValue(node, h["cf_str"]("AXValue"), val_cf) == 0
                    finally:
                        cf.CFRelease(val_cf)
                return False
            if kind in {"click", "ax_action"}:
                if action_name == "AXFocus":
                    try:
                        k_true = ctypes.c_void_p.in_dll(cf, "kCFBooleanTrue").value
                        if k_true:
                            return ax.AXUIElementSetAttributeValue(node, h["cf_str"]("AXFocused"), k_true) == 0
                    except Exception:
                        return False
                ax_act = action_name if action_name in ALLOWED_AX_ACTIONS else "AXPress"
                return ax.AXUIElementPerformAction(node, h["cf_str"](ax_act)) == 0
            return False

        chosen_win = h["pick_target_ax_window"](app_ref, win_x, win_y)
        queue = [chosen_win if chosen_win is not None else cf.CFRetain(app_ref)]
        child_attrs = ("AXChildren", "AXVisibleChildren", "AXContents") if chosen_win is not None else ("AXWindows", "AXChildren", "AXVisibleChildren", "AXContents")
        visited = 0
        fallback_node = None
        try:
            while queue and visited < 1200:
                node = queue.pop(0)
                visited += 1
                try:
                    raw_b = get_abs_bounds(node)
                    if raw_b is not None:
                        b = (raw_b[0] - win_x, raw_b[1] - win_y, raw_b[2], raw_b[3])
                        if abs(b[0] - tx) <= 8 and abs(b[1] - ty) <= 8 and abs(b[2] - tw) <= 12 and abs(b[3] - th) <= 12:
                            node_role = get_str_attr(node, "AXRole")
                            if not target_role or node_role == target_role:
                                if _apply_ax(node):
                                    return True
                            elif fallback_node is None:
                                fallback_node = cf.CFRetain(node)
                    for child_attr in child_attrs:
                        ch_ref = copy_attr(node, child_attr)
                        if ch_ref:
                            try:
                                if cf.CFGetTypeID(ch_ref) == h["arr_type_id"]:
                                    c_len = min(int(cf.CFArrayGetCount(ch_ref)), 200)
                                    for idx in range(c_len):
                                        c_ptr = cf.CFArrayGetValueAtIndex(ch_ref, idx)
                                        if c_ptr and len(queue) + visited < 2400:
                                            queue.append(cf.CFRetain(c_ptr))
                            finally:
                                cf.CFRelease(ch_ref)
                finally:
                    cf.CFRelease(node)
            if fallback_node is not None and _apply_ax(fallback_node):
                return True
        finally:
            if fallback_node is not None:
                cf.CFRelease(fallback_node)
            for leftover in queue:
                cf.CFRelease(leftover)
            h["release_cache"]()
            cf.CFRelease(app_ref)
    except Exception:
        pass
    return False


def _invoke_windows_uia_action(window_id: int, runtime_id: str, kind: str, value: str = None, submit: bool = False) -> bool:
    if not runtime_id or os.environ.get("CUA_DISABLE_WINDOWS_UIA") == "1":
        return False
    ps_exe = shutil.which("powershell") or shutil.which("pwsh")
    if not ps_exe:
        return False
    env = {
        **os.environ,
        "CUA_UIA_RID": str(runtime_id),
        "CUA_UIA_KIND": str(kind),
        "CUA_UIA_VALUE": "" if value is None else str(value),
        "CUA_UIA_SUBMIT": "1" if submit else "0",
    }
    ps_script = f"""
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = $utf8NoBom
$ErrorActionPreference = 'Stop'
$deskCode = 'using System; using System.Runtime.InteropServices; public class CuaWinDesk {{ [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr OpenDesktopW(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess); [DllImport("user32.dll")] public static extern bool SetThreadDesktop(IntPtr hDesktop); [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value); }}'
Add-Type -TypeDefinition $deskCode
try {{ [void][CuaWinDesk]::SetProcessDpiAwarenessContext([IntPtr](-4)) }} catch {{}}
$hDesk = [CuaWinDesk]::OpenDesktopW("Default", 0, $false, 0x01FF)
if ($hDesk -ne [IntPtr]::Zero) {{ [void][CuaWinDesk]::SetThreadDesktop($hDesk) }}
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]{int(window_id)})
if ($null -eq $root) {{ exit 1 }}
$ridParts = ($env:CUA_UIA_RID -split '\\.') | ForEach-Object {{ [int]$_ }}
$cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::RuntimeIdProperty, [int[]]$ridParts)
$target = $root.FindFirst([System.Windows.Automation.TreeScope]::Subtree, $cond)
if ($null -eq $target -and $ridParts.Length -ge 2 -and $ridParts[0] -eq 42) {{
    try {{
        $subRoot = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$ridParts[1])
        if ($null -ne $subRoot) {{
            $target = $subRoot.FindFirst([System.Windows.Automation.TreeScope]::Subtree, $cond)
        }}
    }} catch {{}}
}}
if ($null -eq $target) {{ exit 1 }}
$kind = $env:CUA_UIA_KIND
if ($kind -eq 'set_value') {{
    $vp = $null
    if ($target.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$vp)) {{
        $vp.SetValue([string]$env:CUA_UIA_VALUE)
        exit 0
    }}
    exit 1
}}
$ip = $null
if ($target.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$ip)) {{
    $ip.Invoke()
    exit 0
}}
$tp = $null
if ($target.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$tp)) {{
    $tp.Toggle()
    exit 0
}}
$sp = $null
if ($target.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$sp)) {{
    $sp.Select()
    exit 0
}}
$ep = $null
if ($target.TryGetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$ep)) {{
    $ep.Expand()
    exit 0
}}
exit 1
"""
    try:
        res = subprocess.run(
            [ps_exe, "-NoProfile", "-NonInteractive", "-Command", ps_script],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=5.0,
            env=env,
        )
        return res.returncode == 0
    except Exception:
        return False


def _resolve_windows_target_point_full(user32, root_hwnd, rel_x: int, rel_y: int) -> tuple:
    target_hwnd = root_hwnd
    client_x, client_y = int(rel_x), int(rel_y)
    screen_x, screen_y = int(rel_x), int(rel_y)
    cls_name = ""
    try:
        geom = _windows_visible_rect(user32, root_hwnd)
        if geom is None:
            return (target_hwnd, client_x, client_y, screen_x, screen_y, cls_name)
        vis_l, vis_t, _, _, _, _, _, _ = geom
        screen_x = int(vis_l) + int(rel_x)
        screen_y = int(vis_t) + int(rel_y)
        best_area = None
        if hasattr(user32, "EnumChildWindows"):
            enum_proc = _WIN_CALLBACK(ctypes.wintypes.BOOL, ctypes.wintypes.HWND, ctypes.wintypes.LPARAM)

            def child_hit_cb(child_hwnd, _):
                nonlocal target_hwnd, best_area
                if not child_hwnd or not user32.IsWindowVisible(child_hwnd):
                    return True
                crect = RECT()
                if not user32.GetWindowRect(child_hwnd, ctypes.byref(crect)):
                    return True
                if crect.left <= screen_x < crect.right and crect.top <= screen_y < crect.bottom:
                    area = max(1, int(crect.right - crect.left)) * max(1, int(crect.bottom - crect.top))
                    if best_area is None or area <= best_area:
                        best_area = area
                        target_hwnd = ctypes.wintypes.HWND(int(child_hwnd))
                return True

            user32.EnumChildWindows(root_hwnd, enum_proc(child_hit_cb), 0)
        if hasattr(user32, "ScreenToClient"):
            pt = POINT(screen_x, screen_y)
            if user32.ScreenToClient(target_hwnd, ctypes.byref(pt)):
                if pt.x >= 0 and pt.y >= 0:
                    client_x, client_y = int(pt.x), int(pt.y)
        if hasattr(user32, "GetClassNameW"):
            cbuf = ctypes.create_unicode_buffer(128)
            user32.GetClassNameW(target_hwnd, cbuf, 128)
            cls_name = cbuf.value.strip()
    except Exception:
        return (root_hwnd, int(rel_x), int(rel_y), screen_x, screen_y, "")
    return (target_hwnd, client_x, client_y, screen_x, screen_y, cls_name)


def _resolve_windows_target_hwnd_and_client_point(user32, root_hwnd, rel_x: int, rel_y: int) -> tuple:
    target_hwnd, client_x, client_y, _, _, _ = _resolve_windows_target_point_full(user32, root_hwnd, rel_x, rel_y)
    return (target_hwnd, client_x, client_y)


def _macos_ax_hit_test_press(pid: int, abs_x: int, abs_y: int) -> bool:
    if current_platform() != "macos" or not pid or int(pid) <= 0:
        return False
    try:
        h = _load_macos_ax_cf()
        ax = h["ax"]
        cf = h["cf"]
        if not hasattr(ax, "AXUIElementCopyElementAtPosition"):
            h["release_cache"]()
            return False
        ax.AXUIElementCopyElementAtPosition.argtypes = [ctypes.c_void_p, ctypes.c_float, ctypes.c_float, ctypes.POINTER(ctypes.c_void_p)]
        ax.AXUIElementCopyElementAtPosition.restype = ctypes.c_int32
        app_ref = ax.AXUIElementCreateApplication(int(pid))
        if not app_ref:
            h["release_cache"]()
            return False
        hit = ctypes.c_void_p()
        try:
            if ax.AXUIElementCopyElementAtPosition(app_ref, float(abs_x), float(abs_y), ctypes.byref(hit)) != 0 or not hit.value:
                return False
            cur = hit.value
            for _ in range(4):
                for act in ("AXPress", "AXOpen"):
                    if ax.AXUIElementPerformAction(cur, h["cf_str"](act)) == 0:
                        return True
                parent = h["copy_attr"](cur, "AXParent")
                cf.CFRelease(cur)
                if not parent:
                    cur = None
                    break
                cur = parent
            if cur:
                cf.CFRelease(cur)
        finally:
            h["release_cache"]()
            cf.CFRelease(app_ref)
    except Exception:
        return False
    return False


def _macos_event_timestamp_ns() -> int:
    """Return nanoseconds since boot matching CoreGraphics CGEventTimestamp (CLOCK_UPTIME_RAW)."""
    clk = getattr(time, "CLOCK_UPTIME_RAW", 8 if sys.platform == "darwin" else None)
    if clk is not None and hasattr(time, "clock_gettime_ns"):
        try:
            return int(time.clock_gettime_ns(clk))
        except Exception:
            pass
    return int(time.monotonic_ns())


def _stamp_macos_event_timestamp(cg, ev) -> None:
    if ev and hasattr(cg, "CGEventSetTimestamp"):
        cg.CGEventSetTimestamp.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
        cg.CGEventSetTimestamp.restype = None
        cg.CGEventSetTimestamp(ev, _macos_event_timestamp_ns())


def _post_cg_mouse_event(cg, pid: int, ev, window_id: int = 0) -> None:
    _stamp_macos_event_timestamp(cg, ev)
    if pid and int(pid) > 0 and window_id and int(window_id) > 0 and hasattr(cg, "CGEventSetIntegerValueField"):
        cg.CGEventSetIntegerValueField.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
        cg.CGEventSetIntegerValueField.restype = None
        cg.CGEventSetIntegerValueField(ev, 91, int(window_id))
        cg.CGEventSetIntegerValueField(ev, 92, int(window_id))
    if pid and int(pid) > 0 and hasattr(cg, "CGEventPostToPid"):
        cg.CGEventPostToPid.argtypes = [ctypes.c_int32, ctypes.c_void_p]
        cg.CGEventPostToPid.restype = None
        cg.CGEventPostToPid(int(pid), ev)
    else:
        cg.CGEventPost(0, ev)


def _dispatch_macos_scroll(abs_x: int, abs_y: int, delta: int, pid: int = 0, window_id: int = 0):
    cg_path = ctypes.util.find_library("CoreGraphics") or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
    cf_path = ctypes.util.find_library("CoreFoundation") or "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
    cg = ctypes.CDLL(cg_path)
    cf = ctypes.CDLL(cf_path)
    cg.CGEventCreateScrollWheelEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_int32]
    cg.CGEventCreateScrollWheelEvent.restype = ctypes.c_void_p
    cg.CGEventSetLocation.argtypes = [ctypes.c_void_p, _CGPoint]
    cg.CGEventSetLocation.restype = None
    cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
    cg.CGEventPost.restype = None
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None

    src = _create_macos_private_event_source(cg)
    ev = cg.CGEventCreateScrollWheelEvent(src, 0, 1, int(delta))
    if not ev:
        if src:
            cf.CFRelease(src)
        raise ValueError("Failed to create CoreGraphics scroll wheel event")
    try:
        cg.CGEventSetLocation(ev, _CGPoint(float(abs_x), float(abs_y)))
        _post_cg_mouse_event(cg, pid, ev, window_id=window_id)
    finally:
        cf.CFRelease(ev)
        if src:
            cf.CFRelease(src)


def _dispatch_macos_drag(abs_x1: int, abs_y1: int, abs_x2: int, abs_y2: int, steps: int = 8, button: str = "left", hold_ms: int = 120, pid: int = 0, window_id: int = 0):
    cg_path = ctypes.util.find_library("CoreGraphics") or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
    cf_path = ctypes.util.find_library("CoreFoundation") or "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
    cg = ctypes.CDLL(cg_path)
    cf = ctypes.CDLL(cf_path)
    cg.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, _CGPoint, ctypes.c_uint32]
    cg.CGEventCreateMouseEvent.restype = ctypes.c_void_p
    cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
    cg.CGEventPost.restype = None
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None

    if button == "right":
        ev_down, ev_drag, ev_up, cg_btn = 3, 7, 4, 1
    elif button == "middle":
        ev_down, ev_drag, ev_up, cg_btn = 25, 27, 26, 2
    else:
        ev_down, ev_drag, ev_up, cg_btn = 1, 6, 2, 0

    src = _create_macos_private_event_source(cg)

    def _post_pt(ev_type, px, py):
        ev = cg.CGEventCreateMouseEvent(src, ev_type, _CGPoint(float(px), float(py)), cg_btn)
        if ev:
            try:
                _post_cg_mouse_event(cg, pid, ev, window_id=window_id)
            finally:
                cf.CFRelease(ev)

    try:
        _post_pt(ev_down, abs_x1, abs_y1)
        step_sleep = max(0.01, (max(0, int(hold_ms)) / 1000.0) / max(1, int(steps)))
        for i in range(1, max(1, int(steps)) + 1):
            ix = abs_x1 + (abs_x2 - abs_x1) * (i / float(steps))
            iy = abs_y1 + (abs_y2 - abs_y1) * (i / float(steps))
            time.sleep(step_sleep)
            _post_pt(ev_drag, ix, iy)
        _post_pt(ev_up, abs_x2, abs_y2)
    finally:
        if src:
            cf.CFRelease(src)


def _dispatch_macos_click(abs_x: int, abs_y: int, button: str = "left", double: bool = False, hold_ms: int = 0, pid: int = 0, window_id: int = 0) -> bool:
    try:
        cg_path = ctypes.util.find_library("CoreGraphics") or "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
        cf_path = ctypes.util.find_library("CoreFoundation") or "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"
        cg = ctypes.CDLL(cg_path)
        cf = ctypes.CDLL(cf_path)
        cg.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, _CGPoint, ctypes.c_uint32]
        cg.CGEventCreateMouseEvent.restype = ctypes.c_void_p
        cg.CGEventSetIntegerValueField.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]
        cg.CGEventSetIntegerValueField.restype = None
        cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
        cg.CGEventPost.restype = None
        cf.CFRelease.argtypes = [ctypes.c_void_p]
        cf.CFRelease.restype = None

        if button == "right":
            ev_down, ev_up, cg_btn = 3, 4, 1
        elif button == "middle":
            ev_down, ev_up, cg_btn = 25, 26, 2
        else:
            ev_down, ev_up, cg_btn = 1, 2, 0

        src = _create_macos_private_event_source(cg)
        pt = _CGPoint(float(abs_x), float(abs_y))

        def _post(ev_type, click_state: int = 1):
            ev = cg.CGEventCreateMouseEvent(src, ev_type, pt, cg_btn)
            if ev:
                try:
                    if click_state > 1:
                        cg.CGEventSetIntegerValueField(ev, 1, click_state)
                    _post_cg_mouse_event(cg, pid, ev, window_id=window_id)
                finally:
                    cf.CFRelease(ev)

        try:
            _post(5, 1)
            _post(ev_down, 1)
            if hold_ms and int(hold_ms) > 0:
                time.sleep(min(2.0, int(hold_ms) / 1000.0))
            _post(ev_up, 1)
            if double and button == "left":
                time.sleep(0.03)
                _post(ev_down, 2)
                _post(ev_up, 2)
            return True
        finally:
            if src:
                cf.CFRelease(src)
    except Exception:
        return False


def _select_file_windows(window_id: int, file_path: str) -> dict:
    user32 = ctypes.windll.user32
    root_hwnd = ctypes.wintypes.HWND(int(window_id))
    root_pid = ctypes.c_ulong(0)
    root_is_dialog = False
    if user32.IsWindow(root_hwnd):
        user32.GetWindowThreadProcessId(root_hwnd, ctypes.byref(root_pid))
        if hasattr(user32, "GetClassNameW"):
            rc_buf = ctypes.create_unicode_buffer(64)
            user32.GetClassNameW(root_hwnd, rc_buf, 64)
            root_is_dialog = rc_buf.value.strip() == "#32770"

    dialog_hwnd = int(window_id) if root_is_dialog else None
    enum_proc = _WIN_CALLBACK(ctypes.wintypes.BOOL, ctypes.wintypes.HWND, ctypes.wintypes.LPARAM)

    if dialog_hwnd is None:
        for attempt in range(20):
            candidates = []

            def top_cb(hwnd, _):
                if not hwnd or not user32.IsWindowVisible(hwnd):
                    return True
                cls_buf = ctypes.create_unicode_buffer(64)
                user32.GetClassNameW(hwnd, cls_buf, 64)
                if cls_buf.value.strip() == "#32770":
                    pid = ctypes.c_ulong(0)
                    user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
                    owner_id = int(user32.GetWindow(hwnd, GW_OWNER) or 0) if hasattr(user32, "GetWindow") else 0
                    candidates.append((int(hwnd), int(pid.value), owner_id))
                return True

            user32.EnumWindows(enum_proc(top_cb), 0)
            for hwnd_val, pid_val, owner_id in candidates:
                if (root_pid.value and pid_val == int(root_pid.value)) or (owner_id and owner_id == int(window_id)):
                    dialog_hwnd = hwnd_val
                    break
            if dialog_hwnd is not None:
                break
            if attempt < 19:
                time.sleep(0.15)

    if dialog_hwnd is None:
        raise ValueError(f"No file dialog (#32770) owned by window {window_id} appeared within 3.0s")

    dlg_handle = ctypes.wintypes.HWND(dialog_hwnd)
    edit_hwnd = None
    edit_priority = 0  # 3=direct child of ComboBox 1148, 2=Edit with id 1148/1001, 1=fallback Edit
    combo_1148_hwnd = None
    ok_hwnd = None
    if hasattr(user32, "GetDlgItem"):
        item_1148 = user32.GetDlgItem(dlg_handle, 1148)
        if item_1148:
            combo_1148_hwnd = int(item_1148)
            edit_hwnd = int(item_1148)
        item_ok = user32.GetDlgItem(dlg_handle, 1)
        if item_ok:
            ok_hwnd = int(item_ok)

    if combo_1148_hwnd and hasattr(user32, "EnumChildWindows"):
        def find_combo_edit_cb(child, _):
            nonlocal edit_hwnd, edit_priority
            cls_buf = ctypes.create_unicode_buffer(64)
            user32.GetClassNameW(child, cls_buf, 64)
            if cls_buf.value.strip() == "Edit":
                edit_hwnd = int(child)
                edit_priority = 3
                return False
            return True

        user32.EnumChildWindows(ctypes.wintypes.HWND(combo_1148_hwnd), enum_proc(find_combo_edit_cb), 0)

    def find_controls_cb(child, _):
        nonlocal edit_hwnd, edit_priority, ok_hwnd
        cls_buf = ctypes.create_unicode_buffer(64)
        user32.GetClassNameW(child, cls_buf, 64)
        cls_name = cls_buf.value.strip()
        ctrl_id = int(user32.GetDlgCtrlID(child) or 0) if hasattr(user32, "GetDlgCtrlID") else 0
        if cls_name == "Edit" and edit_priority < 3:
            if ctrl_id in {1148, 1001} and edit_priority < 2:
                edit_hwnd = int(child)
                edit_priority = 2
            elif edit_priority < 1 and (edit_hwnd is None or edit_hwnd == combo_1148_hwnd):
                edit_hwnd = int(child)
                edit_priority = 1
        elif cls_name == "Button" and (ctrl_id == 1 or ok_hwnd is None):
            ok_hwnd = int(child)
        return True

    if hasattr(user32, "EnumChildWindows") and (edit_priority < 3 or ok_hwnd is None):
        user32.EnumChildWindows(dlg_handle, enum_proc(find_controls_cb), 0)

    target_edit = ctypes.wintypes.HWND(edit_hwnd if edit_hwnd else dialog_hwnd)
    path_buf = ctypes.create_unicode_buffer(file_path)
    user32.SendMessageW(target_edit, WM_SETTEXT, 0, ctypes.byref(path_buf))
    if combo_1148_hwnd and combo_1148_hwnd != edit_hwnd:
        user32.SendMessageW(ctypes.wintypes.HWND(combo_1148_hwnd), WM_SETTEXT, 0, ctypes.byref(path_buf))
    # Notify EN_CHANGE (0x0300) and CBN_EDITCHANGE (5) so modern IFileOpenDialog updates its internal state
    user32.PostMessageW(dlg_handle, WM_COMMAND, (0x0300 << 16) | 1148, target_edit)
    user32.PostMessageW(dlg_handle, WM_COMMAND, (5 << 16) | 1148, ctypes.wintypes.HWND(combo_1148_hwnd or edit_hwnd or dialog_hwnd))
    if ok_hwnd:
        user32.PostMessageW(ctypes.wintypes.HWND(ok_hwnd), BM_CLICK, 0, 0)
    else:
        user32.PostMessageW(dlg_handle, WM_COMMAND, 1, 0)
        user32.PostMessageW(target_edit, WM_KEYDOWN, 0x0D, 0)
        user32.PostMessageW(target_edit, WM_KEYUP, 0x0D, 0)
    dialog_closed = True
    orphaned_dialog_dismissed = False
    is_live_win32 = isinstance(user32, getattr(ctypes, "WinDLL", object))
    if is_live_win32 and hasattr(user32, "IsWindowVisible"):
        dialog_closed = False
        retried_enter = False
        deadline = time.monotonic() + 1.5
        retry_at = time.monotonic() + 0.45
        while time.monotonic() < deadline:
            time.sleep(0.08)
            if not user32.IsWindow(dlg_handle) or not user32.IsWindowVisible(dlg_handle):
                dialog_closed = True
                break
            if not retried_enter and time.monotonic() >= retry_at:
                retried_enter = True
                user32.PostMessageW(target_edit, WM_KEYDOWN, 0x0D, 0)
                user32.PostMessageW(target_edit, WM_KEYUP, 0x0D, 0)
        if not dialog_closed:
            try:
                user32.PostMessageW(dlg_handle, WM_COMMAND, 2, 0)
                user32.PostMessageW(dlg_handle, WM_CLOSE, 0, 0)
                orphaned_dialog_dismissed = True
            except Exception:
                pass
    return {
        "dialog_window_id": dialog_hwnd,
        "edit_hwnd": edit_hwnd,
        "ok_hwnd": ok_hwnd,
        "path": file_path,
        "dialog_closed": dialog_closed,
        "orphaned_dialog_dismissed": orphaned_dialog_dismissed,
    }


def select_file_in_dialog(
    window_id: int,
    file_path: str,
    trigger_element: int = None,
    trigger_x: int = None,
    trigger_y: int = None,
    cache_dir: Path = None,
) -> dict:
    try:
        resolved = Path(file_path).expanduser().resolve(strict=True)
    except OSError as exc:
        raise ValueError(f"File does not exist: {file_path}") from exc
    if not resolved.is_file():
        raise ValueError(f"File does not exist: {resolved}")
    abs_path = str(resolved)

    if trigger_element is not None:
        dispatch_window_action(window_id, {"type": "click", "element": trigger_element, "button": "left", "double": False}, cache_dir=cache_dir)
        time.sleep(0.45)
    elif trigger_x is not None and trigger_y is not None:
        dispatch_window_action(window_id, {"type": "click", "x": int(trigger_x), "y": int(trigger_y), "button": "left", "double": False}, cache_dir=cache_dir)
        time.sleep(0.45)

    plat = current_platform()
    if plat == "windows":
        return _select_file_windows(window_id, abs_path)

    if plat == "macos":
        pid = resolve_macos_pid_for_window(window_id)
        prior_clip = _snapshot_clipboard()
        can_use_clip = not (prior_clip and prior_clip[0] == "macos_rich_protect")
        if can_use_clip and Path("/usr/bin/osascript").is_file() and _write_clipboard_text(abs_path):
            focus_before = get_foreground_window()
            script = (
                'tell application "System Events"\n'
                f"    set frontmost of (first application process whose unix id is {int(pid)}) to true\n"
                "    delay 0.12\n"
                '    keystroke "g" using {command down, shift down}\n'
                "    delay 0.35\n"
                '    keystroke "v" using {command down}\n'
                "    delay 0.25\n"
                "    key code 36\n"
                "    delay 0.38\n"
                "    key code 36\n"
                "    delay 0.45\n"
                "end tell"
            )
            try:
                res = subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, text=True, timeout=8)
                if res.returncode == 0:
                    return {"window_id": int(window_id), "pid": int(pid), "path": abs_path, "method": "macos_go_to_file_sheet"}
            finally:
                _restore_clipboard(prior_clip)
                if focus_before and focus_before != int(pid):
                    restore_foreground_window(focus_before)

        if _cua_call("hotkey", {"pid": int(pid), "window_id": int(window_id), "keys": ["cmd", "shift", "g"], "delivery_mode": "foreground"}, cache_dir=cache_dir) is not None:
            time.sleep(0.25)
            _cua_call("type_text", {"pid": int(pid), "window_id": int(window_id), "text": abs_path, "delivery_mode": "foreground"}, cache_dir=cache_dir)
            time.sleep(0.15)
            _cua_call("press_key", {"pid": int(pid), "window_id": int(window_id), "key": "return", "delivery_mode": "foreground"}, cache_dir=cache_dir)
            time.sleep(0.25)
            _cua_call("press_key", {"pid": int(pid), "window_id": int(window_id), "key": "return", "delivery_mode": "foreground"}, cache_dir=cache_dir)
            return {"window_id": int(window_id), "pid": int(pid), "path": abs_path, "method": "cua_driver_go_to_file"}

        dispatch_window_action(window_id, {"type": "key", "key": "cmd+shift+g"}, cache_dir=cache_dir)
        time.sleep(0.25)
        dispatch_window_action(window_id, {"type": "paste", "value": abs_path}, cache_dir=cache_dir)
        time.sleep(0.15)
        dispatch_window_action(window_id, {"type": "key", "key": "Return"}, cache_dir=cache_dir)
        time.sleep(0.25)
        dispatch_window_action(window_id, {"type": "key", "key": "Return"}, cache_dir=cache_dir)
        return {"window_id": int(window_id), "pid": int(pid), "path": abs_path, "method": "macos_go_to_file_sheet"}

    dispatch_window_action(window_id, {"type": "key", "key": "ctrl+l"}, cache_dir=cache_dir)
    time.sleep(0.15)
    dispatch_window_action(window_id, {"type": "text", "value": abs_path}, cache_dir=cache_dir)
    time.sleep(0.1)
    dispatch_window_action(window_id, {"type": "key", "key": "Return"}, cache_dir=cache_dir)
    return {"window_id": int(window_id), "path": abs_path, "method": "linux_location_entry"}


def _resolve_windows_vk(user32, key_tok: str) -> tuple:
    low = key_tok.strip().lower()
    if low in {"+", "plus"}:
        return (0xBB, ["shift"])
    if low in NAMED_KEY_CODES_WINDOWS:
        return (NAMED_KEY_CODES_WINDOWS[low], [])
    norm = low.replace("_", "").replace("-", "")
    if norm and norm in NAMED_KEY_CODES_WINDOWS:
        return (NAMED_KEY_CODES_WINDOWS[norm], [])
    if len(low) == 1:
        ch = low[0]
        if ("a" <= ch <= "z") or ("0" <= ch <= "9"):
            return (ord(ch.upper()), [])
        if hasattr(user32, "VkKeyScanW"):
            scanned = int(user32.VkKeyScanW(ord(key_tok[0]))) & 0xFFFF
            if scanned != 0xFFFF:
                extra_mods = []
                shift_state = (scanned >> 8) & 0xFF
                if shift_state & 1:
                    extra_mods.append("shift")
                if shift_state & 2:
                    extra_mods.append("ctrl")
                if shift_state & 4:
                    extra_mods.append("alt")
                return (scanned & 0xFF, extra_mods)
    raise ValueError(f"Unsupported Windows key name: {key_tok}")


def _send_windows_key_chord(user32, msg_hwnd, vk_code: int, modifiers: list, cls_name: str = "", hold_ms: int = 0) -> None:
    mods = list(dict.fromkeys(modifiers or []))
    is_live_win32 = isinstance(user32, getattr(ctypes, "WinDLL", object))
    hold_s = (max(0, min(3000, int(hold_ms or 0))) / 1000.0) if is_live_win32 else 0.0
    if not mods:
        user32.PostMessageW(msg_hwnd, WM_KEYDOWN, int(vk_code), 0)
        try:
            if hold_s > 0:
                time.sleep(hold_s)
        finally:
            user32.PostMessageW(msg_hwnd, WM_KEYUP, int(vk_code), 0)
        return
    if mods == ["ctrl"] and int(vk_code) == ord("A") and cls_name.lower() == "edit" and hasattr(user32, "SendMessageW"):
        user32.SendMessageW(msg_hwnd, EM_SETSEL, 0, -1)
        return
    if mods == ["alt"]:
        alt_lp = 1 << 29
        user32.PostMessageW(msg_hwnd, WM_SYSKEYDOWN, int(vk_code), alt_lp)
        try:
            if hold_s > 0:
                time.sleep(hold_s)
        finally:
            user32.PostMessageW(msg_hwnd, WM_SYSKEYUP, int(vk_code), alt_lp | (1 << 30) | (1 << 31))
        return
    mod_vks = []
    for mod in mods:
        if mod == "ctrl":
            mod_vks.append(VK_CONTROL)
        elif mod == "shift":
            mod_vks.append(VK_SHIFT)
        elif mod == "alt":
            mod_vks.append(VK_MENU)
        elif mod == "cmd":
            mod_vks.append(VK_LWIN)

    attached = False
    cur_tid = 0
    tgt_tid = 0
    orig_kb = (ctypes.c_ubyte * 256)()
    restored_kb = False
    try:
        kernel32 = getattr(ctypes.windll, "kernel32", None)
        if (
            kernel32 is not None
            and hasattr(user32, "AttachThreadInput")
            and hasattr(user32, "GetWindowThreadProcessId")
            and hasattr(user32, "GetKeyboardState")
            and hasattr(user32, "SetKeyboardState")
        ):
            cur_tid = int(kernel32.GetCurrentThreadId())
            tgt_tid = int(user32.GetWindowThreadProcessId(msg_hwnd, None))
            if tgt_tid and cur_tid and tgt_tid != cur_tid:
                attached = bool(user32.AttachThreadInput(cur_tid, tgt_tid, True))
            if user32.GetKeyboardState(orig_kb):
                restored_kb = True
                mod_kb = (ctypes.c_ubyte * 256)(*orig_kb)
                for mvk in mod_vks:
                    mod_kb[mvk] = 0x80
                user32.SetKeyboardState(mod_kb)
        for mvk in mod_vks:
            user32.PostMessageW(msg_hwnd, WM_SYSKEYDOWN if mvk == VK_MENU else WM_KEYDOWN, mvk, 0)
        down_msg = WM_SYSKEYDOWN if VK_MENU in mod_vks and VK_CONTROL not in mod_vks else WM_KEYDOWN
        up_msg = WM_SYSKEYUP if VK_MENU in mod_vks and VK_CONTROL not in mod_vks else WM_KEYUP
        if hold_s > 0:
            user32.PostMessageW(msg_hwnd, down_msg, int(vk_code), 0)
            try:
                time.sleep(hold_s)
            finally:
                user32.PostMessageW(msg_hwnd, up_msg, int(vk_code), 0)
        elif attached and hasattr(user32, "SendMessageW"):
            user32.SendMessageW(msg_hwnd, down_msg, int(vk_code), 0)
            user32.SendMessageW(msg_hwnd, up_msg, int(vk_code), 0)
        else:
            user32.PostMessageW(msg_hwnd, down_msg, int(vk_code), 0)
            user32.PostMessageW(msg_hwnd, up_msg, int(vk_code), 0)
        for mvk in reversed(mod_vks):
            user32.PostMessageW(msg_hwnd, WM_SYSKEYUP if mvk == VK_MENU else WM_KEYUP, mvk, 0)
    finally:
        if restored_kb:
            try:
                user32.SetKeyboardState(orig_kb)
            except Exception:
                pass
        if attached:
            try:
                user32.AttachThreadInput(cur_tid, tgt_tid, False)
            except Exception:
                pass


def _is_custom_or_root_surface(window_id: int, msg_hwnd, cls_name: str) -> bool:
    hwnd_val = int(getattr(msg_hwnd, "value", msg_hwnd) or 0)
    if hwnd_val == int(window_id):
        return True
    if cls_name in MODERN_WINDOWS_RENDER_CLASSES:
        return True
    low = cls_name.lower()
    return any(tok in low for tok in ("sdl", "glfw", "unity", "unreal", "godot", "opengl", "vulkan"))


def _resolve_action_selector(window_id: int, step: dict, cache_dir: Path = None, allow_live: bool = True, prefix: str = ""):
    elem_key = f"{prefix}element" if prefix else "element"
    q_key = f"{prefix}query"
    if elem_key in step and step[elem_key] is not None:
        if not allow_live:
            snap = load_window_snapshot(window_id, cache_dir)
            elements = snap.get("elements") if isinstance(snap, dict) else None
            if not isinstance(elements, list):
                return None
            ref = _validate_element_ref(step[elem_key])
            if isinstance(ref, int):
                return next((e for e in elements if isinstance(e, dict) and int(e.get("index", 0)) == ref), None)
            return next((e for e in elements if isinstance(e, dict) and e.get("element_token") == ref), None)
        return resolve_element_from_snapshot_or_live(window_id, step[elem_key], cache_dir)
    if q_key in step and step[q_key] is not None and allow_live:
        return resolve_element_by_query(
            window_id,
            step[q_key],
            role=step.get(f"{prefix}role"),
            exact=bool(step.get(f"{prefix}exact", False)),
            nth=int(step.get(f"{prefix}nth", 0)),
            wait_ms=step.get("wait_ms") if not prefix else None,
            cache_dir=cache_dir,
        )
    return None


def dispatch_window_action(window_id, action, cache_dir: Path = None):
    plat = current_platform()
    kind = action["type"]
    if kind == "wait_ms":
        time.sleep(action["ms"] / 1000.0)
        return None
    if kind == "wait_change":
        baseline = [element_signature(e) for e in _extract_elements_safe(window_id, cache_dir=cache_dir)]
        deadline = time.monotonic() + (action["ms"] / 1000.0)
        poll_sleep = 0.16 if (plat == "windows" and isinstance(getattr(getattr(ctypes, "windll", None), "user32", None), getattr(ctypes, "WinDLL", object))) else 0.06
        while time.monotonic() < deadline:
            time.sleep(poll_sleep)
            current = [element_signature(e) for e in _extract_elements_safe(window_id, cache_dir=cache_dir)]
            if current != baseline:
                break
        return None
    if kind == "wait_ready":
        wait_for_window_ready(
            window_id,
            ms=action["ms"],
            query=action.get("query"),
            role=action.get("role"),
            exact=bool(action.get("exact", False)),
            cache_dir=cache_dir,
        )
        return None
    if kind == "select_file":
        trig_elem = action.get("element")
        trig_x = action.get("x")
        trig_y = action.get("y")
        trig_resolved = None
        if trig_elem is None and action.get("query"):
            trig_resolved = _resolve_action_selector(window_id, action, cache_dir=cache_dir, allow_live=True)
            if trig_resolved is not None:
                trig_elem = trig_resolved.get("index")
                c = trig_resolved.get("center")
                if isinstance(c, list) and len(c) == 2:
                    trig_x, trig_y = int(c[0]), int(c[1])
        select_file_in_dialog(
            window_id,
            action["path"],
            trigger_element=trig_elem,
            trigger_x=trig_x,
            trigger_y=trig_y,
            cache_dir=cache_dir,
        )
        if trig_x is not None and trig_y is not None:
            return {"resolved_elem": trig_resolved, "center": [int(trig_x), int(trig_y)]}
        return None

    resolved_elem = _resolve_action_selector(window_id, action, cache_dir=cache_dir, allow_live=True)
    if resolved_elem is not None:
        cx, cy = resolved_elem.get("center", [0, 0])
        action = {**action, "x": int(cx), "y": int(cy)}
    action_meta = (
        {"resolved_elem": resolved_elem, "center": [int(action["x"]), int(action["y"])]}
        if "x" in action and "y" in action
        else None
    )

    if kind == "drag":
        fe = _resolve_action_selector(window_id, action, cache_dir=cache_dir, allow_live=True, prefix="from_")
        if fe is not None:
            fx, fy = [int(v) for v in fe.get("center", [0, 0])]
        else:
            fx, fy = int(action["from_x"]), int(action["from_y"])
        te = _resolve_action_selector(window_id, action, cache_dir=cache_dir, allow_live=True, prefix="to_")
        if te is not None:
            tx, ty = [int(v) for v in te.get("center", [0, 0])]
        else:
            tx, ty = int(action["to_x"]), int(action["to_y"])
        drag_meta = {"resolved_elem": te, "center": [tx, ty]}
        steps = max(1, min(64, int(action.get("steps", 8))))
        hold_ms = max(0, min(2000, int(action.get("hold_ms", 120))))
        button = action.get("button", "left")

        if plat == "windows":
            user32 = ctypes.windll.user32
            hwnd = ctypes.wintypes.HWND(int(window_id))
            if not user32.IsWindow(hwnd):
                raise ValueError(f"Window {window_id} does not exist")
            is_live_win32 = isinstance(user32, getattr(ctypes, "WinDLL", object))
            _move_virtual_cursor(window_id, 0, fx, fy, cache_dir=cache_dir)
            _notify_recording_cursor(fx, fy, clicked=True)
            msg_hwnd, cx1, cy1, sx1, sy1, cls_name = _resolve_windows_target_point_full(user32, hwnd, fx, fy)
            sx2 = sx1 + (tx - fx)
            sy2 = sy1 + (ty - fy)
            cx2, cy2 = cx1 + (tx - fx), cy1 + (ty - fy)
            if hasattr(user32, "ScreenToClient"):
                pt2 = POINT(sx2, sy2)
                if user32.ScreenToClient(msg_hwnd, ctypes.byref(pt2)):
                    cx2, cy2 = int(pt2.x), int(pt2.y)
            if button == "left":
                down, up, mask = WM_LBUTTONDOWN, WM_LBUTTONUP, MK_LBUTTON
            elif button == "right":
                down, up, mask = WM_RBUTTONDOWN, WM_RBUTTONUP, MK_RBUTTON
            else:
                down, up, mask = WM_MBUTTONDOWN, WM_MBUTTONUP, MK_MBUTTON
            is_custom = is_live_win32 and _is_custom_or_root_surface(window_id, msg_hwnd, cls_name)
            lp_start = pack_lparam(cx1, cy1)
            lp_end = pack_lparam(cx2, cy2)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, lp_start)
            if is_live_win32 and hold_ms > 0:
                time.sleep(0.03)
            user32.PostMessageW(msg_hwnd, down, mask, lp_start)
            if is_live_win32 and hold_ms > 0:
                time.sleep(0.115 if is_custom else min(0.05, hold_ms / 2000.0))
            step_sleep = (hold_ms / 1000.0) / float(steps) if (is_live_win32 and hold_ms > 0) else 0.0
            for idx in range(1, steps + 1):
                frac = idx / float(steps)
                ix = int(round(cx1 + (cx2 - cx1) * frac))
                iy = int(round(cy1 + (cy2 - cy1) * frac))
                rx = int(round(fx + (tx - fx) * frac))
                ry = int(round(fy + (ty - fy) * frac))
                user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, mask, pack_lparam(ix, iy))
                _notify_recording_cursor(rx, ry, clicked=True)
                if step_sleep > 0:
                    time.sleep(step_sleep)
            if is_custom and hold_ms > 0:
                time.sleep(0.115)
                user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, mask, lp_end)
            user32.PostMessageW(msg_hwnd, up, 0, lp_end)
            _notify_recording_cursor(tx, ty, clicked=False)
            _move_virtual_cursor(window_id, 0, tx, ty, cache_dir=cache_dir)
            return drag_meta
        if plat == "macos":
            pid = resolve_macos_pid_for_window(window_id)
            _move_virtual_cursor(window_id, pid, fx, fy, cache_dir=cache_dir)
            _notify_recording_cursor(fx, fy, clicked=True)
            if _cua_call(
                "drag",
                {"pid": int(pid), "window_id": int(window_id), "from_x": float(fx), "from_y": float(fy), "to_x": float(tx), "to_y": float(ty), "button": button},
                cache_dir=cache_dir,
            ) is None:
                win_x, win_y = _window_origin(window_id)
                _dispatch_macos_drag(win_x + fx, win_y + fy, win_x + tx, win_y + ty, steps=steps, button=button, hold_ms=hold_ms, pid=pid, window_id=window_id)
            _notify_recording_cursor(tx, ty, clicked=False)
            _move_virtual_cursor(window_id, pid, tx, ty, cache_dir=cache_dir)
            return drag_meta
        executable = shutil.which("xdotool")
        if not executable:
            raise ValueError("Background window actions on Linux require xdotool")
        wid = str(int(window_id))
        btn = {"left": "1", "middle": "2", "right": "3"}[button]
        subprocess.run(
            [
                executable,
                "mousemove", "--window", wid, str(fx), str(fy),
                "mousedown", "--window", wid, btn,
                "mousemove", "--window", wid, str(tx), str(ty),
                "mouseup", "--window", wid, btn,
            ],
            capture_output=True,
            timeout=5,
            check=True,
        )
        return drag_meta

    if kind == "move":
        if plat == "macos":
            pid = resolve_macos_pid_for_window(window_id)
            _move_virtual_cursor(window_id, pid, action["x"], action["y"], cache_dir=cache_dir)
        elif plat == "windows":
            _move_virtual_cursor(window_id, 0, action["x"], action["y"], cache_dir=cache_dir)
            user32 = ctypes.windll.user32
            hwnd = ctypes.wintypes.HWND(int(window_id))
            if user32.IsWindow(hwnd):
                target_hwnd, cx, cy = _resolve_windows_target_hwnd_and_client_point(user32, hwnd, action.get("x", 0), action.get("y", 0))
                lparam = pack_lparam(cx, cy)
                user32.PostMessageW(target_hwnd, WM_MOUSEMOVE, 0, lparam)
        elif plat == "linux" and shutil.which("xdotool"):
            subprocess.run([shutil.which("xdotool"), "mousemove", "--window", str(int(window_id)), str(action["x"]), str(action["y"])], capture_output=True, timeout=5, check=True)
        return action_meta

    if plat == "windows":
        user32 = ctypes.windll.user32
        hwnd = ctypes.wintypes.HWND(int(window_id))
        if not user32.IsWindow(hwnd):
            raise ValueError(f"Window {window_id} does not exist")
        is_live_win32 = isinstance(user32, getattr(ctypes, "WinDLL", object))
        if "x" in action and "y" in action:
            _move_virtual_cursor(window_id, 0, action["x"], action["y"], cache_dir=cache_dir)
        if kind == "set_value":
            if resolved_elem and resolved_elem.get("element_token"):
                if _cua_call(
                    "set_value",
                    {"window_id": int(window_id), "element_token": resolved_elem["element_token"], "value": action["value"], "submit": bool(action.get("submit", False))},
                    cache_dir=cache_dir,
                ) is not None:
                    return action_meta
            if resolved_elem and resolved_elem.get("runtime_id"):
                if _invoke_windows_uia_action(window_id, resolved_elem["runtime_id"], "set_value", value=action["value"], submit=bool(action.get("submit", False))):
                    if action.get("submit"):
                        target_for_enter, _, _ = _resolve_windows_target_hwnd_and_client_point(user32, hwnd, action.get("x", 0), action.get("y", 0))
                        user32.PostMessageW(target_for_enter, WM_KEYDOWN, 0x0D, 0)
                        user32.PostMessageW(target_for_enter, WM_KEYUP, 0x0D, 0)
                    return action_meta
            elem_hwnd_int = int(resolved_elem.get("hwnd") or 0) if resolved_elem else 0
            if elem_hwnd_int and elem_hwnd_int != int(window_id) and str(resolved_elem.get("role", "")) not in MODERN_WINDOWS_RENDER_CLASSES:
                target_hwnd = ctypes.wintypes.HWND(elem_hwnd_int)
                buf = ctypes.create_unicode_buffer(action["value"])
                user32.SendMessageW(target_hwnd, WM_SETTEXT, 0, ctypes.byref(buf))
            else:
                target_hwnd, cx, cy = _resolve_windows_target_hwnd_and_client_point(user32, hwnd, action.get("x", 0), action.get("y", 0))
                lparam = pack_lparam(cx, cy)
                user32.PostMessageW(target_hwnd, WM_LBUTTONDOWN, MK_LBUTTON, lparam)
                user32.PostMessageW(target_hwnd, WM_LBUTTONUP, 0, lparam)
                for char in action["value"]:
                    user32.PostMessageW(target_hwnd, WM_CHAR, ord(char), 0)
            if action.get("submit"):
                user32.PostMessageW(target_hwnd, WM_KEYDOWN, 0x0D, 0)
                user32.PostMessageW(target_hwnd, WM_KEYUP, 0x0D, 0)
            return action_meta
        if kind == "ax_action":
            if resolved_elem and resolved_elem.get("element_token"):
                act_name = action["action"]
                tool = "perform_secondary_action" if act_name in {"AXShowMenu", "performSecondaryAction"} else "click"
                if _cua_call(tool, {"window_id": int(window_id), "element_token": resolved_elem["element_token"]}, cache_dir=cache_dir) is not None:
                    return action_meta
            if resolved_elem and resolved_elem.get("runtime_id") and action["action"] not in {"AXShowMenu", "performSecondaryAction"}:
                if _invoke_windows_uia_action(window_id, resolved_elem["runtime_id"], "ax_action"):
                    return action_meta
            if resolved_elem and resolved_elem.get("hwnd"):
                user32.PostMessageW(ctypes.wintypes.HWND(int(resolved_elem["hwnd"])), BM_CLICK, 0, 0)
                return action_meta
            msg_hwnd, cx, cy = _resolve_windows_target_hwnd_and_client_point(user32, hwnd, action["x"], action["y"])
            lparam = pack_lparam(cx, cy)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, lparam)
            user32.PostMessageW(msg_hwnd, WM_LBUTTONDOWN, MK_LBUTTON, lparam)
            user32.PostMessageW(msg_hwnd, WM_LBUTTONUP, 0, lparam)
            return action_meta
        if kind == "click":
            if resolved_elem and resolved_elem.get("element_token") and not action.get("double", False):
                if _cua_call("click", {"window_id": int(window_id), "element_token": resolved_elem["element_token"], "button": action.get("button", "left")}, cache_dir=cache_dir) is not None:
                    return action_meta
            if resolved_elem and resolved_elem.get("runtime_id") and action.get("button", "left") == "left" and not action.get("double", False):
                if _invoke_windows_uia_action(window_id, resolved_elem["runtime_id"], "click"):
                    return action_meta
            if resolved_elem and resolved_elem.get("hwnd") and action.get("button", "left") == "left" and not action.get("double", False):
                child_hwnd = ctypes.wintypes.HWND(int(resolved_elem["hwnd"]))
                if user32.IsWindow(child_hwnd):
                    user32.PostMessageW(child_hwnd, BM_CLICK, 0, 0)
                    return action_meta
            msg_hwnd, cx, cy, _, _, cls_name = _resolve_windows_target_point_full(user32, hwnd, action["x"], action["y"])
            button = action.get("button", "left")
            msg_hwnd_int = int(getattr(msg_hwnd, "value", msg_hwnd) or 0)
            if msg_hwnd_int and msg_hwnd_int != int(window_id) and cls_name.lower() == "button" and button == "left" and not action.get("double"):
                user32.PostMessageW(msg_hwnd, BM_CLICK, 0, 0)
                return action_meta
            lparam = pack_lparam(cx, cy)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, lparam)
            if button == "left":
                down, up, mask = WM_LBUTTONDOWN, WM_LBUTTONUP, MK_LBUTTON
            elif button == "right":
                down, up, mask = WM_RBUTTONDOWN, WM_RBUTTONUP, MK_RBUTTON
            else:
                down, up, mask = WM_MBUTTONDOWN, WM_MBUTTONUP, MK_MBUTTON
            explicit_hold = action.get("hold_ms")
            if explicit_hold is not None:
                hold_s = (int(explicit_hold) / 1000.0) if is_live_win32 else 0.0
            elif is_live_win32 and _is_custom_or_root_surface(window_id, msg_hwnd, cls_name):
                hold_s = 0.115
            else:
                hold_s = 0.0
            if hold_s > 0:
                time.sleep(0.02)
                user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, lparam)
            user32.PostMessageW(msg_hwnd, down, mask, lparam)
            if hold_s > 0:
                time.sleep(hold_s)
                user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, mask, lparam)
            user32.PostMessageW(msg_hwnd, up, 0, lparam)
            if action.get("double") and button == "left":
                user32.PostMessageW(msg_hwnd, WM_LBUTTONDBLCLK, MK_LBUTTON, lparam)
                user32.PostMessageW(msg_hwnd, WM_LBUTTONUP, 0, lparam)
        elif kind == "scroll":
            msg_hwnd, cx, cy, sx, sy, _ = _resolve_windows_target_point_full(user32, hwnd, action["x"], action["y"])
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, pack_lparam(cx, cy))
            wparam = (int(action["delta"]) & 0xFFFF) << 16
            user32.PostMessageW(msg_hwnd, WM_MOUSEWHEEL, wparam, pack_lparam(sx, sy))
        elif kind == "text":
            msg_hwnd, _, _ = _resolve_windows_target_hwnd_and_client_point(user32, hwnd, action.get("x", 10), action.get("y", 10))
            for char in action["value"]:
                user32.PostMessageW(msg_hwnd, WM_CHAR, ord(char), 0)
        elif kind == "paste":
            if resolved_elem and resolved_elem.get("runtime_id"):
                if _invoke_windows_uia_action(window_id, resolved_elem["runtime_id"], "set_value", value=action["value"]):
                    return action_meta
            elem_hwnd_int = int(resolved_elem.get("hwnd") or 0) if resolved_elem else 0
            prior_clip = _snapshot_clipboard()
            try:
                wrote_clip = _write_clipboard_text(action["value"])
                if elem_hwnd_int and elem_hwnd_int != int(window_id) and str(resolved_elem.get("role", "")) not in MODERN_WINDOWS_RENDER_CLASSES:
                    target_hwnd = ctypes.wintypes.HWND(elem_hwnd_int)
                    buf = ctypes.create_unicode_buffer(action["value"])
                    user32.SendMessageW(target_hwnd, WM_SETTEXT, 0, ctypes.byref(buf))
                else:
                    msg_hwnd, cx, cy = _resolve_windows_target_hwnd_and_client_point(user32, hwnd, action.get("x", 10), action.get("y", 10))
                    if "x" in action and "y" in action:
                        lparam = pack_lparam(cx, cy)
                        user32.PostMessageW(msg_hwnd, WM_LBUTTONDOWN, MK_LBUTTON, lparam)
                        user32.PostMessageW(msg_hwnd, WM_LBUTTONUP, 0, lparam)
                    pasted = False
                    if wrote_clip:
                        before_len = int(user32.SendMessageW(msg_hwnd, WM_GETTEXTLENGTH, 0, 0)) if hasattr(user32, "SendMessageW") else 0
                        user32.SendMessageW(msg_hwnd, WM_PASTE, 0, 0)
                        after_len = int(user32.SendMessageW(msg_hwnd, WM_GETTEXTLENGTH, 0, 0)) if hasattr(user32, "SendMessageW") else 0
                        pasted = after_len > before_len
                    if not pasted:
                        for char in action["value"]:
                            user32.PostMessageW(msg_hwnd, WM_CHAR, ord(char), 0)
            finally:
                _restore_clipboard(prior_clip)
        elif kind == "key":
            msg_hwnd, _, _, _, _, cls_name = _resolve_windows_target_point_full(user32, hwnd, action.get("x", 10), action.get("y", 10))
            hold_ms = max(0, min(3000, int(action.get("hold_ms", 0) or 0)))
            if "key" in action:
                mods, key_tok = _parse_key_chord(action["key"])
                code, implicit_mods = _resolve_windows_vk(user32, key_tok)
                _send_windows_key_chord(user32, msg_hwnd, code, [*mods, *implicit_mods], cls_name=cls_name, hold_ms=hold_ms)
            else:
                code = int(action["code"])
                user32.PostMessageW(msg_hwnd, WM_KEYDOWN, code, 0)
                if is_live_win32 and hold_ms > 0:
                    time.sleep(hold_ms / 1000.0)
                user32.PostMessageW(msg_hwnd, WM_KEYUP, code, 0)
        return action_meta

    if plat == "macos":
        pid = resolve_macos_pid_for_window(window_id)

        if kind == "set_value":
            wrote = False
            is_web_elem = bool(resolved_elem and resolved_elem.get("in_web_content"))
            is_popup = bool(resolved_elem and resolved_elem.get("role") in {"AXPopUpButton", "AXComboBox"})
            if resolved_elem and resolved_elem.get("element_token") and (not is_web_elem or is_popup):
                sv = _cua_call(
                    "set_value",
                    {"pid": int(pid), "element_token": resolved_elem["element_token"], "value": action["value"]},
                    cache_dir=cache_dir,
                )
                if sv is not None:
                    wrote = True
            if not wrote and resolved_elem and (not is_web_elem or is_popup):
                wrote = _perform_macos_native_ax_action(pid, window_id, resolved_elem, "set_value", value=action["value"])
            if not wrote and "x" in action and "y" in action:
                tt = _cua_call(
                    "type_text",
                    {"pid": int(pid), "window_id": int(window_id), "x": float(action["x"]), "y": float(action["y"]), "text": action["value"]},
                    cache_dir=cache_dir,
                )
                if tt is not None:
                    wrote = True
            if not wrote and resolved_elem and resolved_elem.get("element_token"):
                tt = _cua_call(
                    "type_text",
                    {"pid": int(pid), "element_token": resolved_elem["element_token"], "text": action["value"]},
                    cache_dir=cache_dir,
                )
                if tt is not None:
                    wrote = True
            if not wrote and resolved_elem:
                wrote = _perform_macos_native_ax_action(pid, window_id, resolved_elem, "set_value", value=action["value"])
            if not wrote:
                if "x" in action and "y" in action:
                    win_x, win_y = _window_origin(window_id)
                    _dispatch_macos_click(win_x + int(action["x"]), win_y + int(action["y"]), pid=pid, window_id=window_id)
                    time.sleep(0.03)
                wrote = _post_macos_text_to_pid(pid, action["value"])
            if not wrote:
                raise ValueError(f"Failed to set_value on macOS pid {pid} in background without stealing focus")
            if action.get("submit"):
                time.sleep(0.08)
                if _cua_call("press_key", {"pid": int(pid), "window_id": int(window_id), "key": "return"}, cache_dir=cache_dir) is None:
                    _post_macos_key_to_pid(pid, 36)
            return action_meta

        if kind == "text":
            tt_args = {"pid": int(pid), "text": action["value"]}
            if "x" in action and "y" in action:
                tt_args["window_id"] = int(window_id)
                tt_args["x"] = float(action["x"])
                tt_args["y"] = float(action["y"])
            elif resolved_elem and resolved_elem.get("element_token"):
                tt_args["element_token"] = resolved_elem["element_token"]
            else:
                tt_args["window_id"] = int(window_id)
            if _cua_call("type_text", tt_args, cache_dir=cache_dir) is not None:
                return action_meta
            if _post_macos_text_to_pid(pid, action["value"]):
                return action_meta
            raise ValueError(f"Failed to type text to macOS pid {pid} in background without stealing focus")

        if kind == "paste":
            if "x" in action and "y" in action:
                focused_ok = False
                if resolved_elem and resolved_elem.get("element_token"):
                    focused_ok = _cua_call("click", {"pid": int(pid), "element_token": resolved_elem["element_token"], "action": "press", "button": "left"}, cache_dir=cache_dir) is not None
                if not focused_ok and resolved_elem:
                    focused_ok = _perform_macos_native_ax_action(pid, window_id, resolved_elem, "ax_action", action_name="AXFocus")
                if not focused_ok:
                    if _cua_call("click", {"pid": int(pid), "window_id": int(window_id), "x": float(action["x"]), "y": float(action["y"]), "button": "left", "count": 1}, cache_dir=cache_dir) is None:
                        win_x, win_y = _window_origin(window_id)
                        abs_fx, abs_fy = win_x + int(action["x"]), win_y + int(action["y"])
                        if not _macos_ax_hit_test_press(pid, abs_fx, abs_fy):
                            _dispatch_macos_click(abs_fx, abs_fy, pid=pid, window_id=window_id)
                time.sleep(0.05)
            prior_clip = _snapshot_clipboard()
            if prior_clip and prior_clip[0] == "macos_rich_protect":
                if _post_macos_text_to_pid(pid, action["value"]):
                    return action_meta
            try:
                if _write_clipboard_text(action["value"]):
                    hk_args = {"pid": int(pid), "window_id": int(window_id), "keys": ["cmd", "v"]}
                    if "x" in action and "y" in action:
                        hk_args["x"] = float(action["x"])
                        hk_args["y"] = float(action["y"])
                    if _cua_call("hotkey", hk_args, cache_dir=cache_dir) is None:
                        if not _post_macos_key_to_pid(pid, 9, ["cmd"]):
                            if not _post_macos_text_to_pid(pid, action["value"]):
                                raise ValueError(f"Failed to paste to macOS pid {pid} in background")
                    time.sleep(0.08)
                elif not _post_macos_text_to_pid(pid, action["value"]):
                    raise ValueError(f"Failed to type paste fallback to macOS pid {pid} in background")
            finally:
                _restore_clipboard(prior_clip)
            return action_meta

        if kind == "key":
            if "key" in action:
                mods, key_tok = _parse_key_chord(action["key"])
                if key_tok not in NAMED_KEY_CODES_MACOS:
                    raise ValueError(f"Unsupported macOS key name: {key_tok}")
                kcode = NAMED_KEY_CODES_MACOS[key_tok]
                if mods:
                    hk_args = {"pid": int(pid), "window_id": int(window_id), "keys": [*mods, key_tok.lower()]}
                    if "x" in action and "y" in action:
                        hk_args["x"] = float(action["x"])
                        hk_args["y"] = float(action["y"])
                    if _cua_call("hotkey", hk_args, cache_dir=cache_dir) is not None:
                        return action_meta
                    if _post_macos_key_to_pid(pid, kcode, mods):
                        return action_meta
                    raise ValueError(f"Failed to send hotkey {action['key']} to macOS pid {pid} in background")
                pk_args = {"pid": int(pid), "window_id": int(window_id), "key": key_tok.lower()}
                if "x" in action and "y" in action:
                    pk_args["x"] = float(action["x"])
                    pk_args["y"] = float(action["y"])
                if _cua_call("press_key", pk_args, cache_dir=cache_dir) is not None:
                    return action_meta
                if _post_macos_key_to_pid(pid, kcode):
                    return action_meta
                raise ValueError(f"Failed to press key {key_tok} on macOS pid {pid} in background")
            if _post_macos_key_to_pid(pid, int(action["code"])):
                return action_meta
            raise ValueError(f"Failed to send key code {action['code']} to macOS pid {pid} in background")

        if kind == "ax_action":
            act_name = action["action"]
            if act_name in {"AXScrollToVisible", "AXFocus", "AXRaise"}:
                if resolved_elem:
                    _perform_macos_native_ax_action(pid, window_id, resolved_elem, "ax_action", action_name=act_name)
                return action_meta
            if resolved_elem and resolved_elem.get("element_token"):
                cua_act = "show_menu" if act_name in {"AXShowMenu", "performSecondaryAction"} else ("confirm" if act_name == "AXConfirm" else ("cancel" if act_name == "AXCancel" else "press"))
                if _cua_call("click", {"pid": int(pid), "element_token": resolved_elem["element_token"], "action": cua_act}, cache_dir=cache_dir) is not None:
                    return action_meta
            if resolved_elem and _perform_macos_native_ax_action(pid, window_id, resolved_elem, "ax_action", action_name=act_name):
                return action_meta
            kind = "click"
            action = {**action, "button": "right" if act_name in {"AXShowMenu", "performSecondaryAction"} else "left", "double": False}

        if kind == "click":
            button = action.get("button", "left")
            double = bool(action.get("double", False))
            hold_ms = action.get("hold_ms")
            if resolved_elem and button == "left" and not double and hold_ms is None:
                eb = resolved_elem.get("bounds") or []
                if resolved_elem.get("in_web_content") and len(eb) == 4 and (int(eb[1]) < 48 or int(eb[1]) + int(eb[3]) > 700):
                    _perform_macos_native_ax_action(pid, window_id, resolved_elem, "ax_action", action_name="AXScrollToVisible")
                if resolved_elem.get("element_token"):
                    if _cua_call("click", {"pid": int(pid), "element_token": resolved_elem["element_token"], "button": button, "action": "press"}, cache_dir=cache_dir) is not None:
                        return action_meta
                if _perform_macos_native_ax_action(pid, window_id, resolved_elem, "click", action_name="AXPress"):
                    return action_meta
            elif resolved_elem and resolved_elem.get("element_token") and not double and hold_ms is None:
                if _cua_call("click", {"pid": int(pid), "element_token": resolved_elem["element_token"], "button": button}, cache_dir=cache_dir) is not None:
                    return action_meta
            if _cua_call(
                "click",
                {"pid": int(pid), "window_id": int(window_id), "x": float(action["x"]), "y": float(action["y"]), "button": button, "count": 2 if double else 1},
                cache_dir=cache_dir,
            ) is not None:
                return action_meta
            win_x, win_y = _window_origin(window_id)
            abs_cx, abs_cy = win_x + int(action["x"]), win_y + int(action["y"])
            if button == "left" and not double and hold_ms is None and _macos_ax_hit_test_press(pid, abs_cx, abs_cy):
                return action_meta
            if _dispatch_macos_click(
                abs_cx,
                abs_cy,
                button=button,
                double=double,
                hold_ms=int(hold_ms or 0),
                pid=pid,
                window_id=window_id,
            ):
                return action_meta
            raise ValueError(f"Failed to click macOS pid {pid} in background")

        if kind == "scroll":
            delta = int(action["delta"])
            direction = "up" if delta > 0 else "down"
            if abs(delta) >= 500:
                scroll_by = "page"
                amount = max(1, min(10, abs(delta) // 500))
            else:
                scroll_by = "line"
                amount = max(1, min(50, abs(delta) // 35 or 1))
            scroll_args = {"pid": int(pid), "direction": direction, "by": scroll_by, "amount": amount}
            if resolved_elem and resolved_elem.get("element_token"):
                scroll_args["element_token"] = resolved_elem["element_token"]
            else:
                scroll_args["window_id"] = int(window_id)
                scroll_args["x"] = float(action["x"])
                scroll_args["y"] = float(action["y"])
            if _cua_call("scroll", scroll_args, cache_dir=cache_dir) is not None:
                return action_meta
            win_x, win_y = _window_origin(window_id)
            _dispatch_macos_scroll(win_x + int(action["x"]), win_y + int(action["y"]), delta, pid=pid, window_id=window_id)
            return action_meta

        raise ValueError(f"Unsupported macOS background action: {kind}")

    executable = shutil.which("xdotool")
    if not executable:
        raise ValueError("Background window actions on Linux require xdotool")
    wid = str(int(window_id))
    if kind == "set_value":
        subprocess.run([executable, "mousemove", "--window", wid, str(action["x"]), str(action["y"]), "click", "--window", wid, "1"], capture_output=True, timeout=5, check=True)
        subprocess.run([executable, "type", "--window", wid, "--delay", "5", action["value"]], capture_output=True, timeout=10, check=True)
        if action.get("submit"):
            subprocess.run([executable, "key", "--window", wid, "Return"], capture_output=True, timeout=5, check=True)
    elif kind in {"click", "ax_action"}:
        btn = "3" if kind == "ax_action" and action.get("action") in {"AXShowMenu", "performSecondaryAction"} else {"left": "1", "middle": "2", "right": "3"}[action.get("button", "left")]
        cmd = [executable, "mousemove", "--window", wid, str(action["x"]), str(action["y"]), "click", "--window", wid]
        if action.get("double"):
            cmd.extend(["--repeat", "2", "--delay", "50"])
        cmd.append(btn)
        subprocess.run(cmd, capture_output=True, timeout=5, check=True)
    elif kind == "scroll":
        btn = "4" if action["delta"] > 0 else "5"
        subprocess.run([executable, "mousemove", "--window", wid, str(action["x"]), str(action["y"]), "click", "--window", wid, btn], capture_output=True, timeout=5, check=True)
    elif kind in {"text", "paste"}:
        if kind == "paste" and "x" in action and "y" in action:
            subprocess.run([executable, "mousemove", "--window", wid, str(action["x"]), str(action["y"]), "click", "--window", wid, "1"], capture_output=True, timeout=5, check=True)
        subprocess.run([executable, "type", "--window", wid, "--delay", "5", action["value"]], capture_output=True, timeout=10, check=True)
    elif kind == "key":
        key_arg = str(action["key"]) if "key" in action else str(action["code"])
        subprocess.run([executable, "key", "--window", wid, key_arg], capture_output=True, timeout=5, check=True)
    return action_meta


def _resolve_endpoint_xy(window_id: int, step: dict, x_key: str, y_key: str, elem_key: str, cache_dir: Path = None, allow_live: bool = True, query_prefix: str = ""):
    if x_key in step and y_key in step and type(step[x_key]) is int and type(step[y_key]) is int:
        return (int(step[x_key]), int(step[y_key]))
    q_key = f"{query_prefix}query" if query_prefix else "query"
    if (elem_key in step and step[elem_key] is not None) or (q_key in step and step[q_key] is not None):
        try:
            elem = _resolve_action_selector(window_id, step, cache_dir=cache_dir, allow_live=allow_live, prefix=query_prefix)
            if elem is not None:
                center = elem.get("center")
                if isinstance(center, list) and len(center) == 2:
                    return (int(center[0]), int(center[1]))
        except Exception:
            return None
    return None


def _action_start_coordinates(window_id: int, step: dict, cache_dir: Path = None, allow_live: bool = True):
    if step.get("type") == "drag":
        return _resolve_endpoint_xy(window_id, step, "from_x", "from_y", "from_element", cache_dir, allow_live=allow_live, query_prefix="from_")
    return None


def _action_target_coordinates(window_id: int, step: dict, cache_dir: Path = None, allow_live: bool = True):
    if step.get("type") == "drag":
        return _resolve_endpoint_xy(window_id, step, "to_x", "to_y", "to_element", cache_dir, allow_live=allow_live, query_prefix="to_")
    return _resolve_endpoint_xy(window_id, step, "x", "y", "element", cache_dir, allow_live=allow_live)


def _action_roi_box(window_id: int, step: dict, frame_size: tuple, cache_dir: Path = None, resolved_elem: dict = None, scale: tuple = (1.0, 1.0)):
    w, h = int(frame_size[0]), int(frame_size[1])
    if w <= 2 or h <= 2:
        return None
    sx, sy = float(scale[0]), float(scale[1])
    kind = step.get("type")
    if kind == "drag":
        start_xy = _action_start_coordinates(window_id, step, cache_dir)
        end_xy = _action_target_coordinates(window_id, step, cache_dir)
        if start_xy is None or end_xy is None:
            return None
        pad = 80
        left = max(0, int(round((min(start_xy[0], end_xy[0]) - pad) * sx)))
        top = max(0, int(round((min(start_xy[1], end_xy[1]) - pad) * sy)))
        right = min(w, int(round((max(start_xy[0], end_xy[0]) + pad) * sx)))
        bottom = min(h, int(round((max(start_xy[1], end_xy[1]) + pad) * sy)))
        return (left, top, right, bottom) if right > left and bottom > top else None
    if kind in {"scroll", "click", "set_value", "paste", "ax_action"}:
        elem = resolved_elem
        if elem is None and "element" in step and step["element"] is not None:
            try:
                elem = resolve_element_from_snapshot_or_live(window_id, step["element"], cache_dir)
            except Exception:
                elem = None
        if elem is not None:
            bounds = elem.get("bounds")
            if isinstance(bounds, list) and len(bounds) == 4:
                pad = 60 if kind == "scroll" else 48
                left = max(0, int(round((int(bounds[0]) - pad) * sx)))
                top = max(0, int(round((int(bounds[1]) - pad) * sy)))
                right = min(w, int(round((int(bounds[0]) + int(bounds[2]) + pad) * sx)))
                bottom = min(h, int(round((int(bounds[1]) + int(bounds[3]) + pad) * sy)))
                if right > left and bottom > top:
                    return (left, top, right, bottom)
        xy = _action_target_coordinates(window_id, step, cache_dir, allow_live=("query" not in step))
        if xy is None:
            return None
        half = 180 if kind == "scroll" else 120
        left = max(0, int(round((xy[0] - half) * sx)))
        top = max(0, int(round((xy[1] - half) * sy)))
        right = min(w, int(round((xy[0] + half) * sx)))
        bottom = min(h, int(round((xy[1] + half) * sy)))
        return (left, top, right, bottom) if right > left and bottom > top else None
    return None


def _macos_cursor_micro_hop(window_id: int, step: dict, cache_dir: Path = None) -> bool:
    if current_platform() != "macos":
        return False
    kind = step.get("type")
    if kind not in {"click", "scroll", "drag"}:
        return False
    orig_cursor = get_cursor_pos()
    orig_focus = get_foreground_window()
    target_pid = resolve_macos_pid_for_window(window_id)
    win_x, win_y = _window_origin(window_id)
    try:
        if orig_focus != target_pid:
            restore_foreground_window(window_id)
            time.sleep(0.05)
        if kind == "click":
            xy = _action_target_coordinates(window_id, step, cache_dir)
            if xy is None:
                return False
            abs_x, abs_y = win_x + int(xy[0]), win_y + int(xy[1])
            set_cursor_pos((abs_x, abs_y))
            time.sleep(0.025)
            cur = get_cursor_pos()
            if cur is not None and (abs(cur[0] - abs_x) > 12 or abs(cur[1] - abs_y) > 12):
                return False
            return _dispatch_macos_click(
                abs_x,
                abs_y,
                button=step.get("button", "left"),
                double=bool(step.get("double", False)),
                hold_ms=int(step.get("hold_ms") or 0),
            )
        if kind == "scroll":
            xy = _action_target_coordinates(window_id, step, cache_dir)
            if xy is None:
                return False
            abs_x, abs_y = win_x + int(xy[0]), win_y + int(xy[1])
            set_cursor_pos((abs_x, abs_y))
            time.sleep(0.025)
            cur = get_cursor_pos()
            if cur is not None and (abs(cur[0] - abs_x) > 12 or abs(cur[1] - abs_y) > 12):
                return False
            _dispatch_macos_scroll(abs_x, abs_y, int(step["delta"]))
            return True
        if kind == "drag":
            start_xy = _action_start_coordinates(window_id, step, cache_dir)
            end_xy = _action_target_coordinates(window_id, step, cache_dir)
            if start_xy is None or end_xy is None:
                return False
            set_cursor_pos((win_x + int(start_xy[0]), win_y + int(start_xy[1])))
            time.sleep(0.025)
            _dispatch_macos_drag(
                win_x + int(start_xy[0]),
                win_y + int(start_xy[1]),
                win_x + int(end_xy[0]),
                win_y + int(end_xy[1]),
                steps=int(step.get("steps", 8)),
                button=step.get("button", "left"),
                hold_ms=int(step.get("hold_ms", 120)),
            )
            return True
    finally:
        if orig_cursor is not None:
            set_cursor_pos(orig_cursor)
        if orig_focus and orig_focus != target_pid and get_foreground_window() != orig_focus:
            restore_foreground_window(orig_focus)
    return False


def _windows_cursor_micro_hop(window_id: int, step: dict, cache_dir: Path = None) -> bool:
    if current_platform() != "windows" or not hasattr(ctypes, "windll"):
        return False
    attach_interactive_desktop()
    user32 = ctypes.windll.user32
    hwnd = ctypes.wintypes.HWND(int(window_id))
    if not user32.IsWindow(hwnd):
        return False
    orig_cursor = get_cursor_pos()
    kind = step.get("type")
    try:
        if kind == "click":
            xy = _action_target_coordinates(window_id, step, cache_dir)
            if xy is None:
                return False
            msg_hwnd, cx, cy, sx, sy, _ = _resolve_windows_target_point_full(user32, hwnd, xy[0], xy[1])
            button = step.get("button", "left")
            if button == "left":
                down, up, mask = WM_LBUTTONDOWN, WM_LBUTTONUP, MK_LBUTTON
            elif button == "right":
                down, up, mask = WM_RBUTTONDOWN, WM_RBUTTONUP, MK_RBUTTON
            else:
                down, up, mask = WM_MBUTTONDOWN, WM_MBUTTONUP, MK_MBUTTON
            injected = (int(sx), int(sy))
            lp = pack_lparam(cx, cy)
            set_cursor_pos(injected)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, lp)
            time.sleep(0.025)
            cur = get_cursor_pos()
            if cur is not None and (abs(cur[0] - injected[0]) > 12 or abs(cur[1] - injected[1]) > 12):
                return False
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, lp)
            user32.PostMessageW(msg_hwnd, down, mask, lp)
            time.sleep(0.11)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, mask, lp)
            user32.PostMessageW(msg_hwnd, up, 0, lp)
            if step.get("double") and button == "left":
                user32.PostMessageW(msg_hwnd, WM_LBUTTONDBLCLK, MK_LBUTTON, lp)
                user32.PostMessageW(msg_hwnd, WM_LBUTTONUP, 0, lp)
            time.sleep(0.03)
            return True
        if kind == "scroll":
            xy = _action_target_coordinates(window_id, step, cache_dir)
            if xy is None:
                return False
            msg_hwnd, cx, cy, sx, sy, _ = _resolve_windows_target_point_full(user32, hwnd, xy[0], xy[1])
            injected = (int(sx), int(sy))
            set_cursor_pos(injected)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, pack_lparam(cx, cy))
            time.sleep(0.035)
            cur = get_cursor_pos()
            if cur is not None and (abs(cur[0] - injected[0]) > 12 or abs(cur[1] - injected[1]) > 12):
                return False
            wparam = (int(step["delta"]) & 0xFFFF) << 16
            user32.PostMessageW(msg_hwnd, WM_MOUSEWHEEL, wparam, pack_lparam(sx, sy))
            time.sleep(0.045)
            return True
        if kind == "drag":
            start_xy = _action_start_coordinates(window_id, step, cache_dir)
            end_xy = _action_target_coordinates(window_id, step, cache_dir)
            if start_xy is None or end_xy is None:
                return False
            msg_hwnd, scx, scy, ssx, ssy, _ = _resolve_windows_target_point_full(user32, hwnd, start_xy[0], start_xy[1])
            _, ecx, ecy, esx, esy, _ = _resolve_windows_target_point_full(user32, hwnd, end_xy[0], end_xy[1])
            steps_n = int(step.get("steps", 8))
            set_cursor_pos((int(ssx), int(ssy)))
            start_lp = pack_lparam(scx, scy)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, 0, start_lp)
            time.sleep(0.03)
            user32.PostMessageW(msg_hwnd, WM_LBUTTONDOWN, MK_LBUTTON, start_lp)
            time.sleep(0.06)
            last_inj = (int(ssx), int(ssy))
            for idx in range(1, steps_n + 1):
                cur = get_cursor_pos()
                if cur is not None and (abs(cur[0] - last_inj[0]) > 14 or abs(cur[1] - last_inj[1]) > 14):
                    user32.PostMessageW(msg_hwnd, WM_LBUTTONUP, 0, start_lp)
                    return False
                frac = idx / float(steps_n)
                ix = int(round(ssx + (esx - ssx) * frac))
                iy = int(round(ssy + (esy - ssy) * frac))
                icx = int(round(scx + (ecx - scx) * frac))
                icy = int(round(scy + (ecy - scy) * frac))
                set_cursor_pos((ix, iy))
                last_inj = (ix, iy)
                user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, MK_LBUTTON, pack_lparam(icx, icy))
                time.sleep(0.025)
            end_lp = pack_lparam(ecx, ecy)
            time.sleep(0.115)
            user32.PostMessageW(msg_hwnd, WM_MOUSEMOVE, MK_LBUTTON, end_lp)
            user32.PostMessageW(msg_hwnd, WM_LBUTTONUP, 0, end_lp)
            time.sleep(0.04)
            return True
    finally:
        if orig_cursor is not None:
            set_cursor_pos(orig_cursor)
    return False


def _notify_recording_cursor(rel_x: int, rel_y: int, clicked: bool = False):
    recorder = getattr(_RECORDING_TLS, "recorder", None)
    if recorder is not None:
        recorder.set_cursor((int(rel_x), int(rel_y)), click_hold_s=0.18 if clicked else 0.0)


def _encode_mp4_windows_mf(frames: list, destination: Path, fps: int = DEFAULT_VIDEO_FPS, timestamps_s: list = None) -> dict:
    if not frames:
        raise ValueError("No frames to encode")
    raw_w, raw_h = frames[0].size
    w = max(2, int(raw_w) & ~1)
    h = max(2, int(raw_h) & ~1)
    fps = max(1, min(60, int(fps)))
    target_bitrate = min(25_000_000, max(8_000_000, int(w * h * fps * 0.22)))

    def _guid(d1, d2, d3, d4):
        return _GUID(d1, d2, d3, (ctypes.c_ubyte * 8)(*d4))

    mf_mt_major_type = _guid(0x48EBA18E, 0xF8C9, 0x4687, [0xBF, 0x11, 0x0A, 0x74, 0xC9, 0xF9, 0x6A, 0x8F])
    mf_mt_subtype = _guid(0xF7E34C9A, 0x42E8, 0x4714, [0xB7, 0x4B, 0xCB, 0x29, 0xD7, 0x2C, 0x35, 0xE5])
    mf_mt_avg_bitrate = _guid(0x20332624, 0xFB0D, 0x4D9E, [0xBD, 0x0D, 0xCB, 0xF6, 0x78, 0x6C, 0x10, 0x2E])
    mf_mt_interlace_mode = _guid(0xE2724BB8, 0xE676, 0x4806, [0xB4, 0xB2, 0xA8, 0xD6, 0xEF, 0xB4, 0x4C, 0xCD])
    mf_mt_frame_size = _guid(0x1652C33D, 0xD6B2, 0x4012, [0xB8, 0x34, 0x72, 0x03, 0x08, 0x49, 0xA3, 0x7D])
    mf_mt_frame_rate = _guid(0xC459A2E8, 0x3D2C, 0x4E44, [0xB1, 0x32, 0xFE, 0xE5, 0x15, 0x6C, 0x7B, 0xB0])
    mf_mt_pixel_aspect = _guid(0xC6376A1E, 0x8D0A, 0x4027, [0xBE, 0x45, 0x6D, 0x9A, 0x0A, 0xD3, 0x9B, 0xB6])
    mf_mt_default_stride = _guid(0x644B4E48, 0x1E02, 0x4516, [0xB0, 0xEB, 0xC0, 0x1C, 0xA9, 0xD4, 0x9A, 0xC6])
    mf_media_type_video = _guid(0x73646976, 0x0000, 0x0010, [0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])
    mf_video_format_h264 = _guid(0x34363248, 0x0000, 0x0010, [0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])
    mf_video_format_rgb32 = _guid(22, 0x0000, 0x0010, [0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71])

    ole32 = ctypes.windll.ole32
    mfplat = ctypes.windll.mfplat
    mfreadwrite = ctypes.windll.mfreadwrite

    def vcall(ptr, idx, restype, *argtypes):
        vtbl = ctypes.cast(ptr, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
        fn = _WIN_CALLBACK(restype, ctypes.c_void_p, *argtypes)(vtbl[idx])
        return lambda *args: fn(ptr, *args)

    def com_release(ptr):
        if ptr and ptr.value:
            vcall(ptr, 2, ctypes.c_ulong)()

    ole32.CoInitializeEx(None, 2)
    hr = mfplat.MFStartup(0x00020070, 0)
    if hr < 0:
        raise ValueError(f"MFStartup failed: {hex(hr & 0xFFFFFFFF)}")

    writer = ctypes.c_void_p()
    try:
        hr = mfreadwrite.MFCreateSinkWriterFromURL(ctypes.c_wchar_p(str(destination)), None, None, ctypes.byref(writer))
        if hr < 0 or not writer.value:
            raise ValueError(f"MFCreateSinkWriterFromURL failed: {hex(hr & 0xFFFFFFFF)}")

        out_mt = ctypes.c_void_p()
        mfplat.MFCreateMediaType(ctypes.byref(out_mt))
        try:
            vcall(out_mt, 24, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.POINTER(_GUID))(ctypes.byref(mf_mt_major_type), ctypes.byref(mf_media_type_video))
            vcall(out_mt, 24, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.POINTER(_GUID))(ctypes.byref(mf_mt_subtype), ctypes.byref(mf_video_format_h264))
            vcall(out_mt, 21, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint32)(ctypes.byref(mf_mt_avg_bitrate), target_bitrate)
            vcall(out_mt, 21, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint32)(ctypes.byref(mf_mt_interlace_mode), 2)
            vcall(out_mt, 22, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint64)(ctypes.byref(mf_mt_frame_size), (w << 32) | h)
            vcall(out_mt, 22, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint64)(ctypes.byref(mf_mt_frame_rate), (fps << 32) | 1)
            vcall(out_mt, 22, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint64)(ctypes.byref(mf_mt_pixel_aspect), (1 << 32) | 1)
            stream_idx = ctypes.c_uint32(0)
            hr = vcall(writer, 3, ctypes.c_long, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32))(out_mt, ctypes.byref(stream_idx))
            if hr < 0:
                raise ValueError(f"IMFSinkWriter::AddStream failed: {hex(hr & 0xFFFFFFFF)}")
        finally:
            com_release(out_mt)

        in_mt = ctypes.c_void_p()
        mfplat.MFCreateMediaType(ctypes.byref(in_mt))
        try:
            vcall(in_mt, 24, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.POINTER(_GUID))(ctypes.byref(mf_mt_major_type), ctypes.byref(mf_media_type_video))
            vcall(in_mt, 24, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.POINTER(_GUID))(ctypes.byref(mf_mt_subtype), ctypes.byref(mf_video_format_rgb32))
            vcall(in_mt, 21, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint32)(ctypes.byref(mf_mt_interlace_mode), 2)
            vcall(in_mt, 21, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint32)(ctypes.byref(mf_mt_default_stride), w * 4)
            vcall(in_mt, 22, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint64)(ctypes.byref(mf_mt_frame_size), (w << 32) | h)
            vcall(in_mt, 22, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint64)(ctypes.byref(mf_mt_frame_rate), (fps << 32) | 1)
            vcall(in_mt, 22, ctypes.c_long, ctypes.POINTER(_GUID), ctypes.c_uint64)(ctypes.byref(mf_mt_pixel_aspect), (1 << 32) | 1)
            hr = vcall(writer, 4, ctypes.c_long, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_void_p)(stream_idx.value, in_mt, None)
            if hr < 0:
                raise ValueError(f"IMFSinkWriter::SetInputMediaType failed: {hex(hr & 0xFFFFFFFF)}")
        finally:
            com_release(in_mt)

        hr = vcall(writer, 5, ctypes.c_long)()
        if hr < 0:
            raise ValueError(f"IMFSinkWriter::BeginWriting failed: {hex(hr & 0xFFFFFFFF)}")

        default_dur = max(1, 10_000_000 // fps)
        use_pts = isinstance(timestamps_s, list) and len(timestamps_s) == len(frames)
        last_pts_hns = -1
        for idx, frame in enumerate(frames):
            rgba = frame if frame.mode == "RGBA" else frame.convert("RGBA")
            if rgba.size != (w, h):
                rgba = rgba.crop((0, 0, w, h))
            # MF_MT_DEFAULT_STRIDE = +w * 4 specifies top-down row order in Media Foundation
            bgra = rgba.tobytes("raw", "BGRA")
            if use_pts:
                base_t = float(timestamps_s[0])
                rel_s = max(0.0, float(timestamps_s[idx]) - base_t)
                pts_hns = max(last_pts_hns + 10_000, int(round(rel_s * 10_000_000))) if last_pts_hns >= 0 else 0
                if idx + 1 < len(frames):
                    next_rel_s = max(rel_s, float(timestamps_s[idx + 1]) - base_t)
                    dur_hns = max(default_dur // 2, int(round((next_rel_s - rel_s) * 10_000_000)))
                else:
                    dur_hns = default_dur
                last_pts_hns = pts_hns
            else:
                pts_hns = idx * default_dur
                dur_hns = default_dur
            mbuf = ctypes.c_void_p()
            mfplat.MFCreateMemoryBuffer(len(bgra), ctypes.byref(mbuf))
            try:
                dst = ctypes.c_void_p()
                vcall(mbuf, 3, ctypes.c_long, ctypes.POINTER(ctypes.c_void_p), ctypes.c_void_p, ctypes.c_void_p)(ctypes.byref(dst), None, None)
                ctypes.memmove(dst.value, bgra, len(bgra))
                vcall(mbuf, 4, ctypes.c_long)()
                vcall(mbuf, 6, ctypes.c_long, ctypes.c_uint32)(len(bgra))
                sample = ctypes.c_void_p()
                mfplat.MFCreateSample(ctypes.byref(sample))
                try:
                    vcall(sample, 42, ctypes.c_long, ctypes.c_void_p)(mbuf)
                    vcall(sample, 36, ctypes.c_long, ctypes.c_int64)(pts_hns)
                    vcall(sample, 38, ctypes.c_long, ctypes.c_int64)(dur_hns)
                    hr = vcall(writer, 6, ctypes.c_long, ctypes.c_uint32, ctypes.c_void_p)(stream_idx.value, sample)
                    if hr < 0:
                        raise ValueError(f"IMFSinkWriter::WriteSample failed: {hex(hr & 0xFFFFFFFF)}")
                finally:
                    com_release(sample)
            finally:
                com_release(mbuf)

        hr = vcall(writer, 11, ctypes.c_long)()
        if hr < 0:
            raise ValueError(f"IMFSinkWriter::Finalize failed: {hex(hr & 0xFFFFFFFF)}")
    except BaseException:
        com_release(writer)
        writer = ctypes.c_void_p()
        destination.unlink(missing_ok=True)
        raise
    finally:
        com_release(writer)
        mfplat.MFShutdown()

    return {
        "output": str(destination),
        "frames": len(frames),
        "fps": fps,
        "size": [w, h],
        "encoder": "windows_media_foundation_h264",
    }


class _Mp4StreamRecorder:
    def __init__(self, output_path: Path, fps: int = DEFAULT_VIDEO_FPS, overwrite: bool = False):
        self.destination = prepare_output_file(output_path, overwrite=overwrite)
        self.tmp_destination = self.destination.with_name(f".{self.destination.stem}.tmp-{os.getpid()}.mp4")
        self.tmp_destination.unlink(missing_ok=True)
        self.fps = max(1, min(60, int(fps)))
        self.ffmpeg = find_media_tool("ffmpeg")
        self.proc = None
        self.size = None
        self.start_t = None
        self.written_frames = 0
        self.last_frame_bytes = None
        self.mf_frames = []
        self.mf_timestamps = []
        self.aborted = False
        self._lock = threading.Lock()

    def _start_ffmpeg(self, w: int, h: int):
        cmd = [
            self.ffmpeg,
            "-hide_banner",
            "-loglevel",
            "error",
            "-y",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgba",
            "-s",
            f"{w}x{h}",
            "-r",
            str(self.fps),
            "-i",
            "pipe:0",
            "-an",
            "-c:v",
            "libx264",
            "-preset",
            "veryfast",
            "-tune",
            "animation",
            "-crf",
            "17",
            "-profile:v",
            "high",
            "-pix_fmt",
            "yuv420p",
            "-movflags",
            "+faststart",
            str(self.tmp_destination),
        ]
        self.proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    def push_frame(self, frame: Image.Image, timestamp_s: float = None, min_frames: int = 1):
        now_s = time.monotonic() if timestamp_s is None else float(timestamp_s)
        with self._lock:
            if self.aborted:
                return
            if self.size is None:
                raw_w, raw_h = frame.size
                self.size = (max(2, int(raw_w) & ~1), max(2, int(raw_h) & ~1))
                self.start_t = now_s
                if self.ffmpeg:
                    self._start_ffmpeg(self.size[0], self.size[1])
            w, h = self.size
            rgba = frame if frame.mode == "RGBA" else frame.convert("RGBA")
            if rgba.size != (w, h):
                rgba = rgba.crop((0, 0, w, h))
            if self.ffmpeg and self.proc is not None and self.proc.stdin is not None:
                raw_bytes = rgba.tobytes("raw", "RGBA")
                if self.last_frame_bytes is not None and timestamp_s is not None:
                    elapsed = max(0.0, now_s - self.start_t)
                    target_idx = int(round(elapsed * self.fps))
                    gap = min(max(0, target_idx - self.written_frames), self.fps * 5)
                    for _ in range(gap):
                        self.proc.stdin.write(self.last_frame_bytes)
                        self.written_frames += 1
                copies = max(1, int(min_frames))
                for _ in range(copies):
                    self.proc.stdin.write(raw_bytes)
                    self.written_frames += 1
                self.last_frame_bytes = raw_bytes
            else:
                self.mf_frames.append(rgba)
                self.mf_timestamps.append(now_s)

    def abort(self):
        with self._lock:
            self.aborted = True
            proc = self.proc
            self.proc = None
        if proc is not None:
            try:
                if proc.stdin:
                    proc.stdin.close()
            except Exception:
                pass
            try:
                proc.kill()
                proc.wait(timeout=3)
            except Exception:
                pass
        self.tmp_destination.unlink(missing_ok=True)

    def finish(self):
        with self._lock:
            if self.size is None or self.aborted:
                proc_none = True
            else:
                proc_none = False
                w, h = self.size
                proc = self.proc
                self.proc = None
        if proc_none:
            self.abort()
            return None
        try:
            if proc is not None:
                stderr_bytes = b""
                try:
                    if proc.stdin:
                        proc.stdin.close()
                        proc.stdin = None
                    _, stderr_bytes = proc.communicate(timeout=60)
                finally:
                    rc = proc.returncode
                if rc != 0:
                    raise ValueError(f"ffmpeg encoding failed: {stderr_bytes.decode('utf-8', 'replace')[-400:].strip()}")
                os.replace(self.tmp_destination, self.destination)
                return {
                    "output": str(self.destination),
                    "frames": self.written_frames,
                    "fps": self.fps,
                    "size": [w, h],
                    "encoder": "ffmpeg_h264",
                }
            if current_platform() == "windows":
                meta = _encode_mp4_windows_mf(
                    self.mf_frames,
                    self.tmp_destination,
                    fps=self.fps,
                    timestamps_s=self.mf_timestamps,
                )
                os.replace(self.tmp_destination, self.destination)
                meta["output"] = str(self.destination)
                return meta
            raise ValueError("MP4 recording requires ffmpeg on macOS/Linux or Windows Media Foundation on Windows")
        except BaseException:
            self.abort()
            raise


class _ContinuousVideoRecorder:
    def __init__(self, window_id: int, stream: _Mp4StreamRecorder, fps: int = DEFAULT_VIDEO_FPS, show_cursor: bool = True):
        self.window_id = int(window_id)
        self.stream = stream
        self.fps = max(1, min(60, int(fps)))
        self.show_cursor = bool(show_cursor)
        self.cursor_xy = None
        self._click_until = 0.0
        self.latest_raw_img = None
        self.latest_ts = 0.0
        self.latest_seq = 0
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._stop_event = threading.Event()
        self._thread = None

    @property
    def is_running(self) -> bool:
        return self._thread is not None and self._thread.is_alive()

    def set_cursor(self, xy, click_hold_s: float = 0.0):
        with self._lock:
            self.cursor_xy = (int(xy[0]), int(xy[1])) if xy is not None else None
            if click_hold_s > 0.0:
                self._click_until = max(self._click_until, time.monotonic() + float(click_hold_s))

    def glide_cursor(self, from_xy, to_xy, duration_s: float = 0.075):
        if from_xy is None or to_xy is None or from_xy == to_xy:
            if to_xy is not None:
                self.set_cursor(to_xy)
            return
        steps = 3
        step_dt = max(0.01, float(duration_s) / float(steps))
        for idx in range(1, steps + 1):
            frac = idx / float(steps)
            gx = int(round(from_xy[0] + (to_xy[0] - from_xy[0]) * frac))
            gy = int(round(from_xy[1] + (to_xy[1] - from_xy[1]) * frac))
            self.set_cursor((gx, gy))
            if idx < steps:
                time.sleep(step_dt)

    def start(self):
        t0 = time.monotonic()
        init_raw = _capture_window_image(self.window_id)
        with self._cond:
            self.latest_raw_img = init_raw
            self.latest_ts = t0
            self.latest_seq = 1
        self.stream.push_frame(init_raw, timestamp_s=t0, min_frames=1)
        self._thread = threading.Thread(target=self._run_loop, name="cua-video-recorder", daemon=True)
        self._thread.start()
        return init_raw

    def _run_loop(self):
        try:
            attach_interactive_desktop()
        except Exception:
            pass
        interval = 1.0 / float(self.fps)
        next_tick = time.monotonic() + interval
        while not self._stop_event.is_set():
            wait_s = next_tick - time.monotonic()
            if wait_s > 0 and self._stop_event.wait(wait_s):
                break
            t_cap = time.monotonic()
            try:
                raw_img = _capture_window_image(self.window_id)
            except Exception:
                raw_img = None
            if raw_img is not None and not self._stop_event.is_set():
                with self._cond:
                    self.latest_raw_img = raw_img
                    self.latest_ts = t_cap
                    self.latest_seq += 1
                    c_xy = self.cursor_xy
                    clicked = t_cap < self._click_until
                    self._cond.notify_all()
                annotated = (
                    _draw_cursor_on_image(raw_img, c_xy[0], c_xy[1], label="AGENT", clicked=clicked)
                    if (self.show_cursor and c_xy is not None)
                    else raw_img
                )
                try:
                    self.stream.push_frame(annotated, timestamp_s=t_cap, min_frames=1)
                except Exception:
                    break
            next_tick += interval
            now = time.monotonic()
            if next_tick < now:
                next_tick = now

    def latest_frame(self):
        with self._lock:
            return self.latest_raw_img

    def latest_or_fresh_frame(self, min_ts: float, timeout: float = 0.30):
        deadline = time.monotonic() + max(0.01, float(timeout))
        with self._cond:
            while self.latest_ts < min_ts and not self._stop_event.is_set():
                rem = deadline - time.monotonic()
                if rem <= 0:
                    break
                self._cond.wait(rem)
            return self.latest_raw_img

    def stop(self):
        self._stop_event.set()
        with self._cond:
            self._cond.notify_all()
        if self._thread is not None:
            self._thread.join(timeout=3.0)
            self._thread = None


def _encode_mp4_frames(frames: list, output_path: Path, fps: int = DEFAULT_VIDEO_FPS, timestamps_s: list = None, overwrite: bool = False) -> dict:
    if not frames:
        raise ValueError("Cannot encode MP4 from empty frame list")
    recorder = _Mp4StreamRecorder(output_path, fps=fps, overwrite=overwrite)
    try:
        use_ts = isinstance(timestamps_s, list) and len(timestamps_s) == len(frames)
        for idx, frame in enumerate(frames):
            ts = float(timestamps_s[idx]) if use_ts else None
            recorder.push_frame(frame, timestamp_s=ts, min_frames=1)
        return recorder.finish()
    except BaseException:
        recorder.abort()
        raise


def _step_summary_label(step: dict) -> str:
    kind = step.get("type", "action")
    if kind == "wait_ready":
        q_str = f' q="{str(step["query"])[:22]}"' if step.get("query") else ""
        return f"wait_ready {step['ms']}ms{q_str}"
    if kind == "drag":
        src = (
            f"el#{step['from_element']}"
            if "from_element" in step
            else (f'q:"{str(step["from_query"])[:18]}"' if "from_query" in step else f"({step.get('from_x')},{step.get('from_y')})")
        )
        dst = (
            f"el#{step['to_element']}"
            if "to_element" in step
            else (f'q:"{str(step["to_query"])[:18]}"' if "to_query" in step else f"({step.get('to_x')},{step.get('to_y')})")
        )
        return f"drag {src}->{dst}"
    if "element" in step and step["element"] is not None:
        target = f"el#{step['element']}"
    elif "query" in step and step["query"] is not None:
        target = f'q:"{str(step["query"])[:22]}"'
    elif "x" in step and "y" in step:
        target = f"({step['x']},{step['y']})"
    else:
        target = ""
    extra = ""
    if kind in {"set_value", "text", "paste"}:
        extra = f" '{str(step.get('value', ''))[:24]}'"
    elif kind == "key":
        extra = f" {step.get('key') or step.get('code')}"
    elif kind == "scroll":
        extra = f" delta={step.get('delta')}"
    return f"{kind} {target}{extra}".strip()


def execute_batch(
    window_id,
    actions,
    mode="background",
    min_idle_ms=1500,
    capture_after=None,
    cache_dir: Path = None,
    show_cursor: bool = True,
    record_mp4: Path = None,
    fps: int = DEFAULT_VIDEO_FPS,
    contact_sheet: Path = None,
    sweep_dir: Path = None,
    overwrite: bool = False,
    idle_wait_ms: int = 0,
    exclude_sweep_paths=None,
    stop_on_unchanged: bool = False,
    inspect_after: bool = False,
    inspect_mode: str = "ax",
    inspect_output: Path = None,
    inspect_query: str = None,
    wait_ready_ms: int = 0,
):
    attach_interactive_desktop()
    window_id = int(window_id)
    if window_id <= 0:
        raise ValueError("window_id must be a positive integer")
    if mode not in {"background", "foreground-burst"}:
        raise ValueError("mode must be background or foreground-burst")
    if inspect_mode not in {"ax", "som", "vision"}:
        raise ValueError("inspect_mode must be ax, som, or vision")
    if type(min_idle_ms) is not int or not 0 <= min_idle_ms <= 60_000:
        raise ValueError("min_idle_ms must be an integer between 0 and 60000")
    if type(idle_wait_ms) is not int or not 0 <= idle_wait_ms <= 30_000:
        raise ValueError("idle_wait_ms must be an integer between 0 and 30000")
    if type(fps) is not int or not 1 <= fps <= 60:
        raise ValueError("fps must be an integer between 1 and 60")
    validated = validate_actions(actions)
    focus_before = get_foreground_window()
    target_focus_id = _window_focus_id(window_id)
    cursor_before = get_cursor_pos()
    if mode == "foreground-burst":
        idle = get_idle_ms()
        if idle < min_idle_ms and idle_wait_ms > 0:
            wait_deadline = time.monotonic() + (idle_wait_ms / 1000.0)
            while time.monotonic() < wait_deadline and idle < min_idle_ms:
                time.sleep(0.08)
                idle = get_idle_ms()
        if idle < min_idle_ms:
            raise ValueError(f"User input idle ({idle}ms) is below required {min_idle_ms}ms; deferring foreground burst")
    sweep_info = (
        sweep_validation_dir(sweep_dir, create=True, remove_empty_dir=False, exclude_paths=exclude_sweep_paths)
        if sweep_dir is not None
        else None
    )
    executed = 0
    aborted = False
    stopped_on_unchanged_step = None
    last_coords = None
    want_frames = record_mp4 is not None or contact_sheet is not None
    mp4_recorder = _Mp4StreamRecorder(Path(record_mp4), fps=fps, overwrite=overwrite) if record_mp4 is not None else None
    live_recorder = _ContinuousVideoRecorder(window_id, mp4_recorder, fps=fps, show_cursor=show_cursor) if mp4_recorder is not None else None
    sheet_items = []
    step_metrics = []
    unchanged_steps = []
    prev_raw_img = None
    cached_scale = None

    def _scale_for_size(sz):
        nonlocal cached_scale
        if cached_scale is None:
            cached_scale = _window_backing_scale(window_id, sz)
        return cached_scale

    is_live_win_hwnd = (
        current_platform() == "windows"
        and hasattr(ctypes, "windll")
        and isinstance(getattr(ctypes.windll, "user32", None), getattr(ctypes, "WinDLL", object))
        and bool(ctypes.windll.user32.IsWindow(ctypes.wintypes.HWND(window_id)))
    )
    is_real_dispatcher = getattr(dispatch_window_action, "__name__", "") == "dispatch_window_action"
    is_live_macos_win = (
        current_platform() == "macos"
        and getattr(_capture_window_image, "__name__", "") == "_capture_window_image"
        and is_real_dispatcher
    )

    def _annotate_frame(raw_img: Image.Image, cursor_xy, clicked=False) -> Image.Image:
        if show_cursor and cursor_xy is not None:
            return _draw_cursor_on_image(
                raw_img,
                cursor_xy[0],
                cursor_xy[1],
                label="AGENT",
                clicked=clicked,
                scale=_scale_for_size(raw_img.size),
            )
        return raw_img

    foreground_claimed = False
    _RECORDING_TLS.recorder = live_recorder
    try:
        if mode == "foreground-burst" and focus_before != target_focus_id:
            restore_foreground_window(window_id)
            foreground_claimed = True
        if want_frames:
            try:
                if live_recorder is not None:
                    prev_raw_img = live_recorder.start()
                else:
                    prev_raw_img = _capture_window_image(window_id)
                if contact_sheet is not None and prev_raw_img is not None:
                    sheet_items.append((_annotate_frame(prev_raw_img, None, clicked=False), "00  Initial window state"))
            except Exception:
                pass
        last_injected_cursor = cursor_before
        for step_idx, step in enumerate(validated, start=1):
            if mode == "foreground-burst" and last_injected_cursor is not None:
                current_cursor = get_cursor_pos()
                if current_cursor is not None and (abs(current_cursor[0] - last_injected_cursor[0]) > 10 or abs(current_cursor[1] - last_injected_cursor[1]) > 10):
                    aborted = True
                    break
            if step["type"] == "wait_ms" and mode == "foreground-burst" and record_mp4 is None and step["ms"] >= 200 and foreground_claimed:
                set_cursor_pos(cursor_before)
                last_injected_cursor = cursor_before
                if focus_before and focus_before != target_focus_id:
                    restore_foreground_window(focus_before)
                foreground_claimed = False

            has_query_sel = any(k in step for k in ("query", "from_query", "to_query"))
            need_pre_coords = (mode == "foreground-burst") or (live_recorder is not None)
            need_cursor_coords = need_pre_coords or ((want_frames or (capture_after is not None and show_cursor)) and not has_query_sel)
            start_xy = _action_start_coordinates(window_id, step, cache_dir, allow_live=is_real_dispatcher) if need_cursor_coords else None
            coords = _action_target_coordinates(window_id, step, cache_dir, allow_live=is_real_dispatcher) if need_cursor_coords else None
            if mode == "foreground-burst" and step["type"] not in {"wait_ms", "wait_ready"}:
                if not foreground_claimed and focus_before != target_focus_id:
                    if get_idle_ms() < min_idle_ms:
                        aborted = True
                        break
                    restore_foreground_window(window_id)
                    foreground_claimed = True
                if coords is not None:
                    win_x, win_y = _window_origin(window_id)
                    injected_pos = (win_x + coords[0], win_y + coords[1])
                    set_cursor_pos(injected_pos)
                    last_injected_cursor = injected_pos

            entry_target = start_xy if (step["type"] == "drag" and start_xy is not None) else coords
            if live_recorder is not None and live_recorder.is_running and entry_target is not None:
                if is_real_dispatcher and last_coords is not None and entry_target != last_coords:
                    live_recorder.glide_cursor(last_coords, entry_target)
                is_click_step = step["type"] in {"click", "drag", "ax_action", "select_file"}
                live_recorder.set_cursor(entry_target, click_hold_s=0.22 if is_click_step else 0.0)
            if coords is not None:
                last_coords = coords

            if step["type"] in {"wait_ms", "wait_ready"}:
                if step["type"] == "wait_ms" and mode == "foreground-burst" and foreground_claimed and last_injected_cursor is not None and is_real_dispatcher:
                    wait_end = time.monotonic() + (step["ms"] / 1000.0)
                    while True:
                        rem_s = wait_end - time.monotonic()
                        if rem_s <= 0:
                            break
                        time.sleep(min(0.08, rem_s))
                        cur_c = get_cursor_pos()
                        if cur_c is not None and (abs(cur_c[0] - last_injected_cursor[0]) > 12 or abs(cur_c[1] - last_injected_cursor[1]) > 12):
                            aborted = True
                            break
                    if aborted:
                        break
                elif cache_dir is None:
                    dispatch_window_action(window_id, step)
                else:
                    dispatch_window_action(window_id, step, cache_dir=cache_dir)
                if live_recorder is not None and live_recorder.is_running:
                    prev_raw_img = live_recorder.latest_frame() or prev_raw_img
                elif want_frames:
                    try:
                        prev_raw_img = _capture_window_image(window_id)
                    except Exception:
                        pass
                executed += 1
                continue

            can_micro_hop = step["type"] in {"scroll", "drag"} or (
                step["type"] == "click" and "element" not in step and "query" not in step
            )
            want_change_check = (stop_on_unchanged or bool(step.get("required"))) and step["type"] in {
                "click",
                "scroll",
                "drag",
                "set_value",
                "paste",
                "ax_action",
            }
            need_live_diff = want_frames or want_change_check or (
                is_live_win_hwnd and is_real_dispatcher and mode == "background" and can_micro_hop
            )
            if need_live_diff and prev_raw_img is None:
                try:
                    prev_raw_img = (
                        live_recorder.latest_frame()
                        if (live_recorder is not None and live_recorder.is_running)
                        else _capture_window_image(window_id)
                    )
                except Exception:
                    prev_raw_img = None

            if cache_dir is None:
                dispatch_meta = dispatch_window_action(window_id, step)
            else:
                dispatch_meta = dispatch_window_action(window_id, step, cache_dir=cache_dir)
            resolved_for_step = None
            if isinstance(dispatch_meta, dict):
                resolved_for_step = dispatch_meta.get("resolved_elem")
                center_meta = dispatch_meta.get("center")
                if isinstance(center_meta, list) and len(center_meta) == 2:
                    last_coords = (int(center_meta[0]), int(center_meta[1]))
            if live_recorder is not None and live_recorder.is_running and last_coords is not None:
                live_recorder.set_cursor(last_coords, click_hold_s=0.14 if step["type"] in {"click", "drag", "ax_action", "select_file"} else 0.0)
            if mode == "background" and focus_before and focus_before != target_focus_id and get_foreground_window() == target_focus_id:
                restore_foreground_window(focus_before)
            executed += 1

            fallback_used = None
            if need_live_diff:
                try:
                    settle_delay = 0.08 if mode == "foreground-burst" else 0.16
                    is_live_window_capture = (is_live_win_hwnd or is_live_macos_win) and is_real_dispatcher
                    if live_recorder is not None and live_recorder.is_running:
                        settle_ts = time.monotonic() + (settle_delay if is_live_window_capture else 0.0)
                        cur_raw_img = live_recorder.latest_or_fresh_frame(settle_ts, timeout=0.35)
                        if cur_raw_img is None:
                            cur_raw_img = _capture_window_image(window_id)
                    else:
                        if is_live_window_capture:
                            time.sleep(settle_delay)
                        cur_raw_img = _capture_window_image(window_id)
                    f_scale = _scale_for_size(cur_raw_img.size)
                    roi_box = _action_roi_box(
                        window_id,
                        step,
                        cur_raw_img.size,
                        cache_dir,
                        resolved_elem=resolved_for_step,
                        scale=f_scale,
                    )
                    frame_pct, roi_pct = (
                        _compute_frame_and_roi_diff_pct(prev_raw_img, cur_raw_img, roi_box)
                        if prev_raw_img is not None
                        else (0.0, None)
                    )
                    eff_pct = roi_pct if roi_pct is not None else frame_pct
                    hop_thresh = 2.0 if step["type"] == "click" else 0.15
                    if (
                        is_live_window_capture
                        and mode == "background"
                        and can_micro_hop
                        and eff_pct < hop_thresh
                        and frame_pct < 12.0
                    ):
                        hop_ran = False
                        if is_live_win_hwnd and get_idle_ms() >= 400:
                            hop_ran = _windows_cursor_micro_hop(window_id, step, cache_dir=cache_dir)
                        if hop_ran:
                            fallback_used = "cursor_micro_hop"
                            if live_recorder is not None and live_recorder.is_running:
                                cur_raw_img = live_recorder.latest_or_fresh_frame(time.monotonic() + 0.11, timeout=0.30) or _capture_window_image(window_id)
                            else:
                                time.sleep(0.11)
                                cur_raw_img = _capture_window_image(window_id)
                            frame_pct, roi_pct = (
                                _compute_frame_and_roi_diff_pct(prev_raw_img, cur_raw_img, roi_box)
                                if prev_raw_img is not None
                                else (0.0, None)
                            )
                            eff_pct = roi_pct if roi_pct is not None else frame_pct

                    metric = {
                        "step": step_idx,
                        "type": step["type"],
                        "summary": _step_summary_label(step),
                        "frame_changed_pct": frame_pct,
                        "target_roi_changed_pct": roi_pct,
                    }
                    if fallback_used:
                        metric["fallback"] = fallback_used
                    step_metrics.append(metric)
                    if (
                        step["type"] in {"click", "scroll", "drag", "set_value", "paste", "ax_action"}
                        and eff_pct < 0.05
                        and frame_pct < 12.0
                    ):
                        unchanged_steps.append(step_idx)

                    if want_frames:
                        is_click = step["type"] in {"click", "drag", "ax_action", "select_file"}
                        step_frame = _annotate_frame(cur_raw_img, last_coords, clicked=is_click)
                        if mp4_recorder is not None and (live_recorder is None or not live_recorder.is_running):
                            mp4_recorder.push_frame(step_frame, timestamp_s=time.monotonic(), min_frames=1)
                        if contact_sheet is not None:
                            sheet_items.append((step_frame, f"Step {step_idx:02d}: {_step_summary_label(step)}"))
                    prev_raw_img = cur_raw_img
                    if step_idx in unchanged_steps and (stop_on_unchanged or bool(step.get("required"))):
                        stopped_on_unchanged_step = step_idx
                        break
                except Exception:
                    pass
    except BaseException:
        if live_recorder is not None:
            live_recorder.stop()
        if mp4_recorder is not None:
            mp4_recorder.abort()
        raise
    finally:
        _RECORDING_TLS.recorder = None
        if live_recorder is not None:
            live_recorder.stop()
        if mode == "foreground-burst":
            set_cursor_pos(cursor_before)
            if focus_before and focus_before != target_focus_id:
                restore_foreground_window(focus_before)
        elif focus_before and focus_before != target_focus_id and get_foreground_window() == target_focus_id:
            restore_foreground_window(focus_before)
    capture_info = None
    if capture_after is not None and not aborted:
        capture_info = (
            capture_window(window_id, capture_after, overwrite=True)
            if overwrite
            else capture_window(window_id, capture_after)
        )
        if show_cursor and last_coords is not None and isinstance(capture_info, dict) and capture_info.get("output"):
            out_path = Path(capture_info["output"])
            if out_path.is_file():
                try:
                    c_scale = _scale_for_size(capture_info.get("size"))
                    render_cursor_overlay(out_path, last_coords[0], last_coords[1], scale=c_scale)
                    capture_info["agent_cursor"] = [last_coords[0], last_coords[1]]
                except Exception:
                    pass
    video_info = None
    if mp4_recorder is not None:
        if aborted:
            mp4_recorder.abort()
        else:
            video_info = mp4_recorder.finish()
    sheet_info = None
    if contact_sheet is not None and not aborted and sheet_items:
        sheet_info = render_contact_sheet(sheet_items, Path(contact_sheet), overwrite=overwrite)
    inspect_after_info = None
    if inspect_after and not aborted:
        if wait_ready_ms and int(wait_ready_ms) > 0 and inspect_mode != "vision":
            wait_for_window_ready(window_id, ms=int(wait_ready_ms), query=inspect_query, cache_dir=cache_dir)
        eff_insp_mode = inspect_mode
        if inspect_output is not None and eff_insp_mode == "ax":
            eff_insp_mode = "som"
        inspect_after_info = inspect_window(
            window_id,
            output_path=inspect_output,
            mode=eff_insp_mode,
            query=inspect_query,
            cache_dir=cache_dir,
            overwrite=overwrite,
        )
    focus_after = get_foreground_window()
    result = {
        "window_id": window_id,
        "mode": mode,
        "executed_actions": executed,
        "total_actions": len(validated),
        "aborted_on_user_input": aborted,
        "focus_preserved": focus_before == focus_after,
        "capture_after": capture_info,
    }
    if stopped_on_unchanged_step is not None:
        result["stopped_on_unchanged_step"] = stopped_on_unchanged_step
    if step_metrics:
        result["step_metrics"] = step_metrics
        result["unchanged_steps"] = unchanged_steps
    if video_info is not None:
        result["record_mp4"] = video_info
    if sheet_info is not None:
        result["contact_sheet"] = sheet_info
    if inspect_after_info is not None:
        result["inspect_after"] = inspect_after_info
    if sweep_info is not None:
        result["swept_validation"] = sweep_info
    return result


def _resolve_windows_browser_executable(app_name: str) -> str:
    found = shutil.which(app_name)
    if found:
        return found
    p = Path(app_name).expanduser()
    if p.is_file():
        return str(p)
    alias_map = {
        "chrome": "chrome.exe",
        "google chrome": "chrome.exe",
        "vivaldi": "vivaldi.exe",
        "msedge": "msedge.exe",
        "edge": "msedge.exe",
        "microsoft edge": "msedge.exe",
        "brave": "brave.exe",
        "brave browser": "brave.exe",
        "firefox": "firefox.exe",
    }
    exe_name = alias_map.get(app_name.strip().lower(), f"{app_name.strip()}.exe" if not app_name.lower().endswith(".exe") else app_name.strip())
    found_exe = shutil.which(exe_name)
    if found_exe:
        return found_exe
    try:
        import winreg
        for hive in (winreg.HKEY_CURRENT_USER, winreg.HKEY_LOCAL_MACHINE):
            try:
                with winreg.OpenKey(hive, rf"Software\Microsoft\Windows\CurrentVersion\App Paths\{exe_name}") as k:
                    val, _ = winreg.QueryValueEx(k, None)
                    if val and Path(val).is_file():
                        return str(val)
            except OSError:
                continue
    except Exception:
        pass
    roots = [
        os.environ.get("LOCALAPPDATA", ""),
        os.environ.get("PROGRAMFILES", r"C:\Program Files"),
        os.environ.get("PROGRAMFILES(X86)", r"C:\Program Files (x86)"),
    ]
    rel_paths = {
        "chrome.exe": ["Google/Chrome/Application/chrome.exe"],
        "vivaldi.exe": ["Vivaldi/Application/vivaldi.exe", "Programs/Vivaldi/Application/vivaldi.exe"],
        "msedge.exe": ["Microsoft/Edge/Application/msedge.exe"],
        "brave.exe": ["BraveSoftware/Brave-Browser/Application/brave.exe"],
        "firefox.exe": ["Mozilla Firefox/firefox.exe"],
    }
    for root in roots:
        if not root:
            continue
        for rel in rel_paths.get(exe_name.lower(), []):
            cand = Path(root) / rel
            if cand.is_file():
                return str(cand)
    return app_name


def open_browser_window(app_name: str, url: str = None, isolated: bool = False) -> dict:
    if not isinstance(app_name, str) or not app_name.strip():
        raise ValueError("app_name must be a non-empty browser name or executable")
    clean_app = app_name.strip()
    if url is not None and (not isinstance(url, str) or not re.match(r"^(https?://|file://|about:blank)", url.strip())):
        raise ValueError("url must start with http://, https://, file://, or about:blank")
    target_url = url.strip() if isinstance(url, str) and url.strip() else "about:blank"

    attach_interactive_desktop()
    focus_before = get_foreground_window()
    before_ids = {int(w.get("window_id", 0)) for w in list_windows()}
    plat = current_platform()
    profile_dir = None
    if isolated:
        profile_path = snapshot_cache_dir() / f"browser-profile-{os.getpid()}-{int(time.time() * 1000)}"
        profile_path.mkdir(parents=True, exist_ok=True)
        profile_dir = str(profile_path)

    is_firefox = "firefox" in clean_app.lower()
    spawned_pid = 0
    chromium_iso_flags = (
        [
            f"--user-data-dir={profile_dir}",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-sync",
            "--no-service-autorun",
            "--password-store=basic",
            "--force-renderer-accessibility",
        ]
        if profile_dir and not is_firefox
        else (["--force-renderer-accessibility"] if not is_firefox else [])
    )

    if plat == "macos":
        cmd = ["/usr/bin/open", "-gna", clean_app, "--args"]
        if is_firefox:
            if profile_dir:
                cmd.extend(["-profile", profile_dir])
            cmd.extend(["-new-window", target_url])
        else:
            cmd.extend([*chromium_iso_flags, "--new-window", target_url])
        subprocess.run(cmd, capture_output=True, timeout=10, check=True)
    elif plat == "windows":
        exe = _resolve_windows_browser_executable(clean_app)
        if is_firefox:
            cmd = [exe]
            if profile_dir:
                cmd.extend(["-profile", profile_dir])
            cmd.extend(["-new-window", target_url])
        else:
            cmd = [exe, *chromium_iso_flags, "--new-window", target_url]
        spawned_pid = _spawn_windows_desktop_process(cmd, show_window=4)
    else:
        exe = shutil.which(clean_app) or clean_app
        if is_firefox:
            cmd = [exe]
            if profile_dir:
                cmd.extend(["-profile", profile_dir])
            cmd.extend(["-new-window", target_url])
        else:
            cmd = [exe, *chromium_iso_flags, "--new-window", target_url]
        proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        spawned_pid = int(proc.pid)

    match_tokens = {clean_app.lower()}
    if plat == "windows":
        try:
            exe_stem = Path(_resolve_windows_browser_executable(clean_app)).stem.lower()
            if exe_stem:
                match_tokens.add(exe_stem)
        except Exception:
            pass

    created_win = None
    deadline = time.monotonic() + 6.0
    while time.monotonic() < deadline:
        time.sleep(0.15)
        for win in list_windows():
            wid = int(win.get("window_id", 0))
            wpid = int(win.get("pid", 0))
            app_field = str(win.get("app", "")).lower()
            title_field = str(win.get("title", "")).lower()
            if wid not in before_ids and (
                (spawned_pid and wpid == spawned_pid)
                or any(tok in title_field or tok in app_field for tok in match_tokens)
            ):
                created_win = win
                break
        if created_win is not None:
            break

    if focus_before and get_foreground_window() != focus_before:
        restore_foreground_window(focus_before)

    focus_after = get_foreground_window()
    return {
        "app": clean_app,
        "pid": spawned_pid,
        "url": target_url,
        "isolated_profile": profile_dir,
        "window": created_win,
        "focus_preserved": focus_before == focus_after,
    }


def open_path(target_path: str, select: bool = False, preserve_focus: bool = False) -> dict:
    if not isinstance(target_path, str) or not target_path.strip():
        raise ValueError("path must be a non-empty path")
    try:
        resolved = Path(target_path).expanduser().resolve(strict=True)
    except OSError as exc:
        raise ValueError(f"Path does not exist: {target_path}") from exc
    reveal_item = bool(select) or resolved.is_file()
    folder_name = (resolved.parent.name if reveal_item else resolved.name).lower()

    attach_interactive_desktop()
    focus_before = get_foreground_window()
    before_ids = {int(w.get("window_id", 0)) for w in list_windows()}
    plat = current_platform()

    if plat == "windows":
        if reveal_item:
            cmd_line = f'explorer.exe /select,"{resolved}"'
        else:
            cmd_line = f'explorer.exe "{resolved}"'
        _spawn_windows_desktop_process(cmd_line, show_window=4 if preserve_focus else 1)
    elif plat == "macos":
        cmd = ["/usr/bin/open", "-R", str(resolved)] if reveal_item else ["/usr/bin/open", str(resolved)]
        subprocess.run(cmd, capture_output=True, timeout=10, check=True)
    else:
        open_dir = str(resolved.parent if reveal_item else resolved)
        exe = shutil.which("xdg-open")
        if not exe:
            raise ValueError("open-path on Linux requires xdg-open")
        subprocess.Popen([exe, open_dir], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)

    matched_win = None
    deadline = time.monotonic() + 3.5
    while time.monotonic() < deadline:
        time.sleep(0.15)
        wins = list_windows()
        for win in wins:
            wid = int(win.get("window_id", 0))
            app_field = str(win.get("app", "")).lower()
            title_field = str(win.get("title", "")).lower()
            is_file_mgr = app_field in {"explorer", "finder"} or "file explorer" in title_field
            if wid not in before_ids and (is_file_mgr or (folder_name and folder_name in title_field)):
                matched_win = win
                break
        if matched_win is None:
            for win in wins:
                title_field = str(win.get("title", "")).lower()
                if folder_name and folder_name in title_field:
                    matched_win = win
                    break
        if matched_win is not None:
            break

    if preserve_focus and focus_before and get_foreground_window() != focus_before:
        restore_foreground_window(focus_before)
    focus_after = get_foreground_window()
    return {
        "path": str(resolved),
        "select": reveal_item,
        "desktop": current_desktop_name(),
        "window": matched_win,
        "focus_preserved": focus_before == focus_after,
    }


def launch_app(
    app: str,
    args: list = None,
    cwd: str = None,
    wait_window_ms: int = 5000,
    preserve_focus: bool = False,
) -> dict:
    if not isinstance(app, str) or not app.strip():
        raise ValueError("app must be a non-empty executable path or application name")
    clean_app = app.strip()
    extra_args = [str(a) for a in (args or [])]
    if type(wait_window_ms) is not int or not 0 <= wait_window_ms <= 30_000:
        raise ValueError("wait_window_ms must be an integer between 0 and 30000")
    resolved_cwd = None
    if cwd is not None and str(cwd).strip():
        try:
            resolved_cwd = str(Path(cwd).expanduser().resolve(strict=True))
        except OSError as exc:
            raise ValueError(f"cwd does not exist: {cwd}") from exc

    attach_interactive_desktop()
    focus_before = get_foreground_window()
    before_ids = {int(w.get("window_id", 0)) for w in list_windows()}
    plat = current_platform()
    spawned_pid = 0
    app_stem = Path(clean_app).stem.lower()

    if plat == "windows":
        cand = Path(clean_app).expanduser()
        exe = str(cand.resolve()) if cand.is_file() else (shutil.which(clean_app) or clean_app)
        app_stem = Path(exe).stem.lower()
        spawned_pid = _spawn_windows_desktop_process(
            [exe, *extra_args],
            cwd=resolved_cwd,
            show_window=4 if preserve_focus else 1,
        )
    elif plat == "macos":
        cand = Path(clean_app).expanduser()
        if cand.is_file() and os.access(cand, os.X_OK):
            proc = subprocess.Popen(
                [str(cand.resolve()), *extra_args],
                cwd=resolved_cwd,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            spawned_pid = int(proc.pid)
        else:
            cmd = ["/usr/bin/open", "-na", clean_app]
            if extra_args:
                cmd.extend(["--args", *extra_args])
            subprocess.run(cmd, cwd=resolved_cwd, capture_output=True, timeout=10, check=True)
    else:
        cand = Path(clean_app).expanduser()
        exe = str(cand.resolve()) if cand.is_file() else (shutil.which(clean_app) or clean_app)
        proc = subprocess.Popen(
            [exe, *extra_args],
            cwd=resolved_cwd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        spawned_pid = int(proc.pid)

    matched_win = None
    if wait_window_ms > 0:
        deadline = time.monotonic() + (wait_window_ms / 1000.0)
        while time.monotonic() < deadline:
            time.sleep(0.12)
            for win in list_windows():
                wid = int(win.get("window_id", 0))
                wpid = int(win.get("pid", 0))
                wapp = str(win.get("app", "")).lower()
                wtitle = str(win.get("title", "")).lower()
                if (spawned_pid and wpid == spawned_pid) or (
                    wid not in before_ids and app_stem and (app_stem in wapp or app_stem in wtitle)
                ):
                    matched_win = win
                    break
            if matched_win is not None:
                break

    if preserve_focus and focus_before and get_foreground_window() != focus_before:
        restore_foreground_window(focus_before)
    focus_after = get_foreground_window()
    return {
        "app": clean_app,
        "pid": spawned_pid,
        "desktop": current_desktop_name(),
        "window": matched_win,
        "focus_preserved": focus_before == focus_after,
    }


def close_app(pid: int = 0, window_id: int = 0, allow_terminate_pid: bool = None) -> bool:
    plat = current_platform()
    if plat == "windows" and hasattr(ctypes, "windll"):
        attach_interactive_desktop()
        user32 = ctypes.windll.user32
        kernel32 = ctypes.windll.kernel32
        if window_id and int(window_id) > 0:
            hwnd = ctypes.wintypes.HWND(int(window_id))
            if not user32.IsWindow(hwnd):
                return True
            user32.PostMessageW(hwnd, 0x0010, 0, 0)  # WM_CLOSE
            for _ in range(30):
                time.sleep(0.05)
                if not user32.IsWindow(hwnd):
                    return True
        if allow_terminate_pid is False:
            return False
        if pid and int(pid) > 0:
            proc_stem = _windows_process_app_name(int(pid)).strip().lower()
            if proc_stem in PROTECTED_WINDOWS_PROCESS_STEMS:
                return False
            if allow_terminate_pid is not True and window_id and int(window_id) > 0:
                try:
                    other_wins = [
                        w
                        for w in list_windows()
                        if int(w.get("pid", 0)) == int(pid) and int(w.get("window_id", 0)) != int(window_id)
                    ]
                    if other_wins:
                        return False
                except Exception:
                    pass
            hproc = kernel32.OpenProcess(0x0001, False, int(pid))  # PROCESS_TERMINATE
            if hproc:
                try:
                    return bool(kernel32.TerminateProcess(hproc, 0))
                finally:
                    kernel32.CloseHandle(hproc)
        return False
    if pid and int(pid) > 0:
        try:
            os.kill(int(pid), 15)
            return True
        except OSError:
            return False
    return False


def _normalize_cli_argv(argv: list) -> list:
    out = []
    i = 0
    value_flags = {"--arg", "--query", "--inspect-query", "--actions-json", "--actions-file"}
    while i < len(argv):
        tok = argv[i]
        if tok in value_flags and i + 1 < len(argv):
            out.append(f"{tok}={argv[i + 1]}")
            i += 2
            continue
        out.append(tok)
        i += 1
    return out


def _compact_element_dict(el: dict) -> dict:
    out = {
        "index": el.get("index"),
        "role": el.get("role", ""),
        "label": el.get("label", ""),
        "center": el.get("center", [0, 0]),
    }
    val = el.get("value")
    if isinstance(val, str) and val:
        out["value"] = val
    if el.get("enabled") is False:
        out["enabled"] = False
    return out


def _compact_diff_summary(diff: dict) -> dict:
    added = diff.get("added") or []
    changed = diff.get("changed") or []
    removed = diff.get("removed") or []
    out = {
        "has_previous": bool(diff.get("has_previous", False)),
        "added_count": len(added),
        "changed_count": len(changed),
        "removed_count": len(removed),
        "unchanged_count": int(diff.get("unchanged_count", 0)),
    }
    if out["has_previous"]:
        out["added_indices"] = [x["index"] for x in added[:25] if isinstance(x, dict) and "index" in x]
        out["changed_indices"] = [x["index"] for x in changed[:25] if isinstance(x, dict) and "index" in x]
    return out


def _compact_inspection_dict(insp: dict) -> dict:
    out = dict(insp)
    if isinstance(insp.get("elements"), list):
        out["elements"] = [_compact_element_dict(e) for e in insp["elements"] if isinstance(e, dict)]
    if isinstance(insp.get("diff"), dict):
        out["diff"] = _compact_diff_summary(insp["diff"])
    return out


def _format_inspection_lines(insp: dict) -> list:
    lines = [
        f"window_id={insp.get('window_id')} mode={insp.get('mode')} elements={insp.get('element_count', 0)} focus_preserved={insp.get('focus_preserved')}"
    ]
    cap = insp.get("capture")
    if isinstance(cap, dict) and cap.get("output"):
        lines.append(f"capture={cap['output']}")
    for el in insp.get("elements") or []:
        if not isinstance(el, dict):
            continue
        cx, cy = (el.get("center") or [0, 0])[:2]
        val = f' val="{str(el["value"])[:48]}"' if el.get("value") else ""
        dis = " [disabled]" if el.get("enabled") is False else ""
        lines.append(f"[{el.get('index')}] {el.get('role', '')} \"{str(el.get('label', ''))[:64]}\"{val}{dis} @({cx},{cy})")
    return lines


def _format_cli_output(result: dict, command: str, fmt: str = "compact") -> str:
    if fmt == "full":
        return json.dumps(result)
    if fmt == "lines":
        if command == "inspect-window":
            return "\n".join(_format_inspection_lines(result))
        if command == "batch-act":
            head = (
                f"window_id={result.get('window_id')} executed={result.get('executed_actions')}/{result.get('total_actions')} "
                f"unchanged={result.get('unchanged_steps', [])} focus_preserved={result.get('focus_preserved')}"
            )
            parts = [head]
            if result.get("stopped_on_unchanged_step") is not None:
                parts.append(f"stopped_on_unchanged_step={result['stopped_on_unchanged_step']}")
            if isinstance(result.get("inspect_after"), dict):
                parts.extend(_format_inspection_lines(result["inspect_after"]))
            return "\n".join(parts)
    if command == "inspect-window":
        return json.dumps(_compact_inspection_dict(result), separators=(",", ":"))
    if command == "batch-act":
        payload = dict(result)
        if isinstance(payload.get("inspect_after"), dict):
            payload["inspect_after"] = _compact_inspection_dict(payload["inspect_after"])
        return json.dumps(payload, separators=(",", ":"))
    return json.dumps(result)


def _add_inline_app_args(subparser) -> None:
    subparser.add_argument("--app", default=None)
    subparser.add_argument("--arg", action="append", default=[])
    subparser.add_argument("--cwd", default=None)
    subparser.add_argument("--wait-window-ms", type=int, default=5000)
    subparser.add_argument("--startup-wait-ms", type=int, default=1200)
    subparser.add_argument("--preserve-focus", action="store_true")
    subparser.add_argument("--close-after", action="store_true")


def _resolve_target_window(args) -> tuple:
    if getattr(args, "app", None):
        if type(args.startup_wait_ms) is not int or not 0 <= args.startup_wait_ms <= 30_000:
            raise ValueError("startup_wait_ms must be an integer between 0 and 30000")
        fg_before = get_foreground_window() if args.preserve_focus else 0
        launch_info = launch_app(
            args.app,
            args=args.arg,
            cwd=args.cwd,
            wait_window_ms=args.wait_window_ms,
            preserve_focus=args.preserve_focus,
        )
        win = launch_info.get("window")
        if not isinstance(win, dict) or not int(win.get("window_id", 0)):
            if args.close_after and launch_info.get("pid"):
                close_app(pid=int(launch_info["pid"]))
            raise ValueError(f"Launched app '{args.app}' did not create a visible window within {args.wait_window_ms}ms")
        if args.startup_wait_ms > 0:
            time.sleep(args.startup_wait_ms / 1000.0)
            if args.preserve_focus and fg_before and get_foreground_window() != fg_before:
                restore_foreground_window(fg_before)
        return int(win["window_id"]), launch_info
    if getattr(args, "window_id", None) is None:
        raise ValueError("Provide --window-id or --app")
    return int(args.window_id), None


def main(argv: list = None):
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass
    parser = argparse.ArgumentParser(description="Non-intrusive window enumeration, unified Set-of-Mark + accessibility inspection, file selection, and chained window actions")
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("list-windows")
    subparsers.add_parser("idle-ms")
    cap_parser = subparsers.add_parser("capture-window")
    cap_parser.add_argument("--window-id", type=int, required=True)
    cap_parser.add_argument("--output", type=Path, required=True)
    cap_parser.add_argument("--overwrite", action="store_true")
    insp_parser = subparsers.add_parser("inspect-window")
    insp_parser.add_argument("--window-id", type=int, default=None)
    insp_parser.add_argument("--mode", choices=["som", "ax", "vision"], default="som")
    insp_parser.add_argument("--max-elements", type=int, default=DEFAULT_MAX_ELEMENTS)
    insp_parser.add_argument("--query", type=str, default=None)
    insp_parser.add_argument("--include-chrome", action="store_true")
    insp_parser.add_argument("--no-diff", action="store_true")
    insp_parser.add_argument("--grid", action="store_true")
    insp_parser.add_argument("--no-grid", action="store_true")
    insp_parser.add_argument("--wait-ready-ms", type=int, default=0)
    insp_parser.add_argument("--format", dest="output_format", choices=["compact", "full", "lines"], default="compact")
    insp_parser.add_argument("--actions-json", default=None)
    insp_parser.add_argument("--actions-file", type=Path, default=None)
    insp_parser.add_argument("--output", type=Path)
    insp_parser.add_argument("--overwrite", action="store_true")
    insp_parser.add_argument("--sweep-dir", type=Path, default=None)
    _add_inline_app_args(insp_parser)
    act_parser = subparsers.add_parser("batch-act")
    act_parser.add_argument("--window-id", type=int, default=None)
    act_parser.add_argument("--actions-json", default=None)
    act_parser.add_argument("--actions-file", type=Path, default=None)
    act_parser.add_argument("--mode", choices=["background", "foreground-burst"], default="background")
    act_parser.add_argument("--min-idle-ms", type=int, default=1500)
    act_parser.add_argument("--idle-wait-ms", type=int, default=2000)
    act_parser.add_argument("--no-cursor", action="store_true")
    act_parser.add_argument("--capture-after", type=Path)
    act_parser.add_argument("--record-mp4", type=Path, default=None)
    act_parser.add_argument("--fps", type=int, default=DEFAULT_VIDEO_FPS)
    act_parser.add_argument("--contact-sheet", type=Path, default=None)
    act_parser.add_argument("--stop-on-unchanged", action="store_true")
    act_parser.add_argument("--inspect-after", action="store_true")
    act_parser.add_argument("--inspect-mode", choices=["ax", "som", "vision"], default="ax")
    act_parser.add_argument("--inspect-output", type=Path, default=None)
    act_parser.add_argument("--inspect-query", type=str, default=None)
    act_parser.add_argument("--wait-ready-ms", type=int, default=None)
    act_parser.add_argument("--format", dest="output_format", choices=["compact", "full", "lines"], default="compact")
    act_parser.add_argument("--overwrite", action="store_true")
    act_parser.add_argument("--sweep-dir", type=Path, default=None)
    _add_inline_app_args(act_parser)
    clean_parser = subparsers.add_parser("clean-validation")
    clean_parser.add_argument("--dir", required=True, dest="directory", type=Path)
    clean_parser.add_argument("--keep-dir", action="store_true")
    file_parser = subparsers.add_parser("select-file")
    file_parser.add_argument("--window-id", type=int, required=True)
    file_parser.add_argument("--path", required=True)
    file_parser.add_argument("--element", default=None)
    file_parser.add_argument("--x", type=int, default=None)
    file_parser.add_argument("--y", type=int, default=None)
    file_parser.add_argument("--capture-after", type=Path)
    file_parser.add_argument("--overwrite", action="store_true")
    bro_parser = subparsers.add_parser("open-browser-window")
    bro_parser.add_argument("--app", required=True)
    bro_parser.add_argument("--url", default="about:blank")
    bro_parser.add_argument("--isolated", action="store_true")
    path_parser = subparsers.add_parser("open-path")
    path_parser.add_argument("--path", required=True)
    path_parser.add_argument("--select", action="store_true")
    path_parser.add_argument("--preserve-focus", action="store_true")
    app_parser = subparsers.add_parser("launch-app")
    app_parser.add_argument("--app", required=True)
    app_parser.add_argument("--arg", action="append", default=[])
    app_parser.add_argument("--cwd", default=None)
    app_parser.add_argument("--wait-window-ms", type=int, default=5000)
    app_parser.add_argument("--preserve-focus", action="store_true")
    raw_argv = sys.argv[1:] if argv is None else list(argv)
    args = parser.parse_args(_normalize_cli_argv(raw_argv))
    out_fmt = getattr(args, "output_format", "compact")
    try:
        attach_interactive_desktop()
        if args.command == "list-windows":
            desktop = current_desktop_name()
            result = {"os": current_platform(), "desktop": desktop, "sandbox_isolated": desktop.lower() != "default", "windows": list_windows()}
        elif args.command == "idle-ms":
            result = {"os": current_platform(), "idle_ms": get_idle_ms()}
        elif args.command == "capture-window":
            result = capture_window(args.window_id, args.output, overwrite=True) if args.overwrite else capture_window(args.window_id, args.output)
        elif args.command == "inspect-window":
            scout_actions = None
            excl = None
            if args.actions_json is not None or args.actions_file is not None:
                scout_actions = load_actions_from_cli(args.actions_json, args.actions_file)
                if args.actions_file is not None and str(args.actions_file) != "-":
                    excl = [args.actions_file]
            target_wid, launch_info = _resolve_target_window(args)
            try:
                insp_kwargs = {
                    "output_path": args.output,
                    "mode": args.mode,
                    "max_elements": args.max_elements,
                    "disable_diff": args.no_diff,
                    "query": args.query,
                    "include_chrome": args.include_chrome,
                    "grid": args.grid,
                    "no_grid": args.no_grid,
                    "sweep_dir": args.sweep_dir,
                }
                if scout_actions is not None:
                    insp_kwargs["actions"] = scout_actions
                if args.overwrite:
                    insp_kwargs["overwrite"] = True
                if excl is not None:
                    insp_kwargs["exclude_sweep_paths"] = excl
                if args.wait_ready_ms and args.wait_ready_ms > 0:
                    insp_kwargs["wait_ready_ms"] = args.wait_ready_ms
                result = inspect_window(target_wid, **insp_kwargs)
                if launch_info is not None:
                    result["launched_app"] = launch_info
            finally:
                if launch_info is not None and args.close_after:
                    close_app(pid=int(launch_info.get("pid", 0)), window_id=target_wid)
            if launch_info is not None and args.close_after:
                result["closed_after"] = True
        elif args.command == "clean-validation":
            result = sweep_validation_dir(args.directory, create=False, remove_empty_dir=not args.keep_dir)
        elif args.command == "select-file":
            step = {"type": "select_file", "path": args.path}
            if args.element is not None:
                step["element"] = int(args.element) if str(args.element).isdigit() else args.element
            elif args.x is not None and args.y is not None:
                step["x"] = args.x
                step["y"] = args.y
            result = execute_batch(args.window_id, [step], capture_after=args.capture_after, overwrite=args.overwrite)
        elif args.command == "open-browser-window":
            result = open_browser_window(args.app, url=args.url, isolated=args.isolated)
        elif args.command == "open-path":
            result = open_path(args.path, select=args.select, preserve_focus=args.preserve_focus)
        elif args.command == "launch-app":
            result = launch_app(
                args.app,
                args=args.arg,
                cwd=args.cwd,
                wait_window_ms=args.wait_window_ms,
                preserve_focus=args.preserve_focus,
            )
        else:
            actions = load_actions_from_cli(args.actions_json, args.actions_file)
            excl_list = []
            if args.actions_file is not None and str(args.actions_file) != "-":
                excl_list.append(args.actions_file)
            if args.inspect_output is not None:
                excl_list.append(args.inspect_output)
            excl = excl_list or None
            caller_focus = get_foreground_window()
            target_wid, launch_info = _resolve_target_window(args)
            target_focus_id = _window_focus_id(target_wid)
            try:
                batch_kwargs = {
                    "show_cursor": not args.no_cursor,
                    "record_mp4": args.record_mp4,
                    "fps": args.fps,
                    "contact_sheet": args.contact_sheet,
                    "sweep_dir": args.sweep_dir,
                }
                if args.overwrite:
                    batch_kwargs["overwrite"] = True
                if args.idle_wait_ms != 2000:
                    batch_kwargs["idle_wait_ms"] = args.idle_wait_ms
                elif args.mode == "foreground-burst":
                    batch_kwargs["idle_wait_ms"] = args.idle_wait_ms
                if excl is not None:
                    batch_kwargs["exclude_sweep_paths"] = excl
                if args.stop_on_unchanged:
                    batch_kwargs["stop_on_unchanged"] = True
                if args.inspect_after:
                    batch_kwargs["inspect_after"] = True
                    batch_kwargs["inspect_mode"] = args.inspect_mode
                    if args.inspect_output is not None:
                        batch_kwargs["inspect_output"] = args.inspect_output
                    if args.inspect_query is not None:
                        batch_kwargs["inspect_query"] = args.inspect_query
                    eff_wait_ready = args.wait_ready_ms if args.wait_ready_ms is not None else 1000
                    if eff_wait_ready > 0:
                        batch_kwargs["wait_ready_ms"] = eff_wait_ready
                elif args.wait_ready_ms is not None and args.wait_ready_ms > 0:
                    batch_kwargs["wait_ready_ms"] = args.wait_ready_ms
                result = execute_batch(
                    target_wid,
                    actions,
                    args.mode,
                    args.min_idle_ms,
                    args.capture_after,
                    **batch_kwargs,
                )
                if launch_info is not None:
                    result["launched_app"] = launch_info
            finally:
                if launch_info is not None and args.close_after:
                    close_app(pid=int(launch_info.get("pid", 0)), window_id=target_wid)
                    if caller_focus and caller_focus != target_focus_id and get_foreground_window() != caller_focus:
                        restore_foreground_window(caller_focus)
            if launch_info is not None and args.close_after:
                result["closed_after"] = True
    except (OSError, ValueError, subprocess.SubprocessError, json.JSONDecodeError) as error:
        parser.exit(2, f"Window CUA failed: {error}\n")
    print(_format_cli_output(result, args.command, out_fmt))


if __name__ == "__main__":
    main()
