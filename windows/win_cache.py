#!/usr/bin/env python3
"""Normalized UI element cache with freshness TTL, ranked lookup, and compact formatting."""

from __future__ import annotations

import re
import threading
import time
from typing import Any


ROLE_ALIASES: dict[str, set[str]] = {
    "button": {"button", "splitbutton", "menuitem", "menubutton"},
    "menubutton": {"button", "splitbutton", "combobox", "menubutton"},
    "input": {"input", "edit", "textbox", "textfield", "textarea", "searchfield", "document", "combobox"},
    "textbox": {"input", "edit", "textbox", "textfield", "textarea", "searchfield"},
    "textfield": {"input", "edit", "textbox", "textfield", "textarea", "searchfield"},
    "textarea": {"input", "edit", "textbox", "textfield", "textarea", "document"},
    "searchfield": {"input", "edit", "textbox", "textfield", "searchfield", "combobox"},
    "edit": {"input", "edit", "textbox", "textfield", "textarea", "searchfield"},
    "link": {"link", "hyperlink"},
    "hyperlink": {"link", "hyperlink"},
    "checkbox": {"checkbox", "checkbutton"},
    "radio": {"radio", "radiobutton"},
    "radiobutton": {"radio", "radiobutton"},
    "combobox": {"combobox", "popupbutton", "menubutton", "dropdown", "select"},
    "select": {"combobox", "popupbutton", "menubutton", "dropdown", "select"},
    "dropdown": {"combobox", "popupbutton", "menubutton", "dropdown", "select"},
    "popupbutton": {"combobox", "popupbutton", "menubutton", "dropdown", "select"},
    "menuitem": {"menuitem"},
    "tab": {"tab", "tabitem"},
    "tabitem": {"tab", "tabitem"},
    "text": {"text", "statictext", "heading"},
    "statictext": {"text", "statictext", "heading"},
    "list": {"list", "listitem"},
}

_SIMPLIFIED_ROLES: dict[str, str] = {
    "button": "button",
    "splitbutton": "button",
    "edit": "input",
    "textbox": "input",
    "hyperlink": "link",
    "link": "link",
    "checkbox": "checkbox",
    "radiobutton": "radio",
    "menuitem": "menuitem",
    "combobox": "combobox",
    "menubutton": "combobox",
    "tab": "tab",
    "tabitem": "tab",
    "text": "text",
    "statictext": "text",
    "heading": "heading",
    "image": "image",
    "slider": "slider",
    "listitem": "listitem",
    "treeitem": "treeitem",
    "dataitem": "dataitem",
}

_TOKEN_SPLIT_RE = re.compile(r"[^0-9a-zA-Z]+")


def simplify_role(raw_role: str, is_tab: bool = False) -> str:
    if is_tab:
        return "tab"
    low = (raw_role or "").strip().lower()
    if low.startswith("controltype."):
        low = low[12:]
    if low.startswith("ax"):
        low = low[2:]
    return _SIMPLIFIED_ROLES.get(low, low or "control")


def _contains_whole_token(haystack: str, needle: str) -> bool:
    h_toks = [t for t in _TOKEN_SPLIT_RE.split(haystack) if t]
    if not h_toks:
        return False
    if needle in h_toks:
        return True
    q_toks = [t for t in _TOKEN_SPLIT_RE.split(needle) if t]
    if len(q_toks) > 1 and len(h_toks) >= len(q_toks):
        q_len = len(q_toks)
        for i in range(len(h_toks) - q_len + 1):
            if h_toks[i : i + q_len] == q_toks:
                return True
    return False


class ElementCache:
    """Per-window cached normalized UI elements keyed by e1..eN with stable-ID preservation and ranked lookup."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._by_window: dict[int, list[dict[str, Any]]] = {}
        self._all_tabs: dict[int, list[dict[str, Any]]] = {}
        self._next_id: dict[int, int] = {}
        self._updated_at: dict[int, float] = {}
        self._coord_space: dict[int, tuple[int, int]] = {}
        self._last_title: dict[int, str] = {}

    @staticmethod
    def _stable_key(item: dict[str, Any]) -> str:
        rid = str(item.get("runtime_id") or "").strip()
        if rid:
            return f"rid|{rid}"
        role_txt = str(item.get("norm_role") or simplify_role(item.get("role", ""), is_tab=bool(item.get("is_tab"))))
        lbl = str(item.get("label") or "").strip()
        bx, by, _, _ = item.get("bounds") or [0, 0, 0, 0]
        return f"{role_txt}|{lbl}|{int(bx) // 24}|{int(by) // 24}"

    @staticmethod
    def _normalize_item(item: dict[str, Any], default_eid: str) -> dict[str, Any]:
        eid = str(item.get("id") or default_eid)
        bounds = item.get("bounds") or [0, 0, 0, 0]
        if not isinstance(bounds, (list, tuple)) or len(bounds) != 4:
            bounds = [0, 0, 0, 0]
        bx, by, bw, bh = [int(v) for v in bounds]
        raw_role = str(item.get("role") or "")
        is_tab = bool(
            item.get("is_tab", False)
            or item.get("is_tab_chrome", False)
            or raw_role.lower() in {"tab", "tabitem"}
        )
        return {
            "id": eid,
            "uia_id": str(item.get("uia_id") or eid),
            "role": raw_role,
            "norm_role": simplify_role(raw_role, is_tab=is_tab),
            "label": str(item.get("label") or ""),
            "value": str(item.get("value") or ""),
            "bounds": [bx, by, bw, bh],
            "center": [bx + (bw // 2), by + (bh // 2)],
            "hwnd": int(item.get("hwnd") or 0),
            "runtime_id": str(item.get("runtime_id") or ""),
            "enabled": bool(item.get("enabled", True)),
            "selected": bool(item.get("selected", False)),
            "is_password": bool(item.get("is_password", False)),
            "in_web_content": bool(item.get("in_web_content", False)),
            "is_tab": is_tab,
        }

    def set_entries(
        self,
        window_id: int,
        raw_entries: list[dict[str, Any]],
        all_tabs: list[dict[str, Any]] | None = None,
        preserve_ids: bool = False,
    ) -> list[dict[str, Any]]:
        normalized: list[dict[str, Any]] = []
        for idx, item in enumerate(raw_entries, 1):
            if not isinstance(item, dict):
                continue
            normalized.append(self._normalize_item(item, f"e{idx}"))

        norm_tabs: list[dict[str, Any]] = []
        if all_tabs:
            for tidx, tab in enumerate(all_tabs, 1):
                if isinstance(tab, dict):
                    norm_tabs.append(self._normalize_item(tab, f"t{tidx}"))

        wid = int(window_id)
        with self._lock:
            prev = self._by_window.get(wid) if preserve_ids else None
            if preserve_ids and prev:
                prev_buckets: dict[str, list[str]] = {}
                prev_non_tab_counts: dict[str, int] = {}
                for old in prev:
                    ok = self._stable_key(old)
                    prev_buckets.setdefault(ok, []).append(old["id"])
                    if not old.get("is_tab"):
                        prev_non_tab_counts[ok] = prev_non_tab_counts.get(ok, 0) + 1
                non_tab_new = [e for e in normalized if not e.get("is_tab")]
                overlap_sample = non_tab_new if non_tab_new else normalized
                sample_counts = dict(prev_non_tab_counts) if non_tab_new else {k: len(v) for k, v in prev_buckets.items()}
                matched_overlap = 0
                for entry in overlap_sample:
                    k = self._stable_key(entry)
                    avail = sample_counts.get(k, 0)
                    if avail > 0:
                        matched_overlap += 1
                        sample_counts[k] = avail - 1
                prev_next_num = max(self._next_id.get(wid, len(prev) + 1), len(prev) + 1)
                screen_turned_over = (len(overlap_sample) >= 4 and matched_overlap * 5 < len(overlap_sample)) or (
                    prev_next_num > 999 and len(overlap_sample) >= 4 and matched_overlap * 2 < len(overlap_sample)
                )
                if not screen_turned_over:
                    next_num = prev_next_num
                    used_ids: set[str] = set()
                    pre_assigned: list[str | None] = [None] * len(normalized)
                    for idx, entry in enumerate(normalized):
                        k = self._stable_key(entry)
                        bucket = prev_buckets.get(k)
                        if bucket:
                            cand = bucket.pop(0)
                            if cand not in used_ids:
                                pre_assigned[idx] = cand
                                used_ids.add(cand)
                    free_cursor = 1
                    for idx, entry in enumerate(normalized):
                        kept = pre_assigned[idx]
                        if kept is not None:
                            entry["id"] = kept
                        elif next_num > 600:
                            while f"e{free_cursor}" in used_ids:
                                free_cursor += 1
                            entry["id"] = f"e{free_cursor}"
                            used_ids.add(entry["id"])
                            free_cursor += 1
                        else:
                            while f"e{next_num}" in used_ids:
                                next_num += 1
                            entry["id"] = f"e{next_num}"
                            used_ids.add(entry["id"])
                            next_num += 1
                    self._next_id[wid] = next_num
                else:
                    self._next_id[wid] = len(normalized) + 1
            else:
                self._next_id[wid] = len(normalized) + 1

            self._by_window[wid] = normalized
            self._all_tabs[wid] = norm_tabs if norm_tabs else [e for e in normalized if e.get("is_tab")]
            self._updated_at[wid] = time.monotonic()
        return normalized

    def get_all_tabs(self, window_id: int) -> list[dict[str, Any]]:
        wid = int(window_id)
        with self._lock:
            tabs = self._all_tabs.get(wid)
            if tabs:
                return list(tabs)
            return [e for e in self._by_window.get(wid, []) if e.get("is_tab")]

    def is_fresh(self, window_id: int, max_age: float = 3.0) -> bool:
        wid = int(window_id)
        with self._lock:
            entries = self._by_window.get(wid)
            ts = self._updated_at.get(wid)
            return bool(entries) and ts is not None and (time.monotonic() - ts) <= max_age

    def invalidate(self, window_id: int) -> None:
        with self._lock:
            self._updated_at.pop(int(window_id), None)

    def get_entries(self, window_id: int) -> list[dict[str, Any]]:
        with self._lock:
            return list(self._by_window.get(int(window_id), []))

    def set_coord_space(self, window_id: int, size: tuple[int, int]) -> None:
        with self._lock:
            self._coord_space[int(window_id)] = (int(size[0]), int(size[1]))

    def get_coord_space(self, window_id: int) -> tuple[int, int] | None:
        with self._lock:
            return self._coord_space.get(int(window_id))

    def set_last_title(self, window_id: int, title: str) -> None:
        with self._lock:
            self._last_title[int(window_id)] = title

    def get_last_title(self, window_id: int) -> str | None:
        with self._lock:
            return self._last_title.get(int(window_id))

    def cached_window_ids(self) -> set[int]:
        with self._lock:
            return (
                set(self._by_window.keys())
                | set(self._all_tabs.keys())
                | set(self._coord_space.keys())
                | set(self._last_title.keys())
            )

    def clear(self, window_id: int | None = None) -> None:
        with self._lock:
            if window_id is None:
                self._by_window.clear()
                self._all_tabs.clear()
                self._next_id.clear()
                self._updated_at.clear()
                self._coord_space.clear()
                self._last_title.clear()
            else:
                wid = int(window_id)
                self._by_window.pop(wid, None)
                self._all_tabs.pop(wid, None)
                self._next_id.pop(wid, None)
                self._updated_at.pop(wid, None)
                self._coord_space.pop(wid, None)
                self._last_title.pop(wid, None)

    @staticmethod
    def _role_matches(item: dict[str, Any], wanted_role: str | None) -> bool:
        if not wanted_role:
            return True
        wr = wanted_role.strip().lower()
        if not wr:
            return True
        if wr.startswith("controltype."):
            wr = wr[12:]
        if wr.startswith("ax") and len(wr) > 2:
            wr = wr[2:]
        norm = str(item.get("norm_role") or simplify_role(item.get("role", ""), is_tab=bool(item.get("is_tab"))))
        raw = str(item.get("role") or "").strip().lower()
        if raw.startswith("controltype."):
            raw = raw[12:]
        if raw.startswith("ax") and len(raw) > 2:
            raw = raw[2:]
        if wr in {"tab", "tabitem"}:
            return bool(item.get("is_tab")) or norm == "tab" or raw in {"tab", "tabitem"}
        if norm == wr or raw == wr:
            return True
        aliases = ROLE_ALIASES.get(wr)
        return bool(aliases and (norm in aliases or raw in aliases))

    def lookup(
        self,
        window_id: int,
        eid: str | None = None,
        query: str | None = None,
        role: str | None = None,
        nth: int = 0,
    ) -> dict[str, Any] | None:
        with self._lock:
            entries = list(self._by_window.get(int(window_id), []))
            extra_tabs = list(self._all_tabs.get(int(window_id), []))
        if eid is not None and str(eid).strip():
            wanted = str(eid).strip()
            for item in entries:
                if item["id"] == wanted:
                    return item
            if not (query and query.strip()):
                return None
        if query is not None and query.strip():
            q = query.strip().lower()

            def _search(pool: list[dict[str, Any]], effective_role: str | None) -> dict[str, Any] | None:
                scored: list[tuple[int, int, dict[str, Any]]] = []
                for idx, item in enumerate(pool):
                    if not self._role_matches(item, effective_role):
                        continue
                    lbl = item["label"].strip().lower()
                    val = item["value"].strip().lower()
                    if lbl == q or val == q:
                        base = 100
                    elif _contains_whole_token(lbl, q) or _contains_whole_token(val, q):
                        base = 80
                    elif lbl.startswith(q) or val.startswith(q):
                        base = 70
                    elif q in lbl:
                        base = 50
                    elif q in val:
                        base = 30
                    else:
                        continue
                    total = base
                    if item.get("norm_role") not in {"text", "heading"}:
                        total += 12
                    if item.get("is_tab"):
                        total += 8
                    if item.get("enabled", True):
                        total += 4
                    scored.append((-total, idx, item))
                if not scored:
                    return None
                scored.sort(key=lambda t: (t[0], t[1]))
                pick = int(nth) if 0 <= int(nth) < len(scored) else 0
                return scored[pick][2]

            hit = _search(entries, role)
            if hit is not None:
                return hit
            role_low = (role or "").strip().lower()
            if role_low == "button":
                popup_hit = _search(entries, "combobox")
                if popup_hit is not None:
                    return popup_hit
            if extra_tabs and (not role_low or role_low == "tab"):
                return _search(extra_tabs, role)
            return None
        if role is not None and role.strip():
            pool = extra_tabs if (role.strip().lower() == "tab" and extra_tabs) else entries
            role_matches = [item for item in pool if self._role_matches(item, role)]
            if role_matches:
                safe_idx = max(0, min(int(nth), len(role_matches) - 1))
                return role_matches[safe_idx]
        return None

    def closest_matches(
        self, window_id: int, query: str, role: str | None = None, limit: int = 3
    ) -> list[str]:
        q_norm = (query or "").strip().lower()
        if not q_norm or limit <= 0:
            return []
        q_tokens = {t for t in _TOKEN_SPLIT_RE.split(q_norm) if len(t) >= 2}
        wid = int(window_id)
        with self._lock:
            entries = list(self._by_window.get(wid, []))
            extra_tabs = list(self._all_tabs.get(wid, []))
        def _run_search(filter_role: str | None) -> list[str]:
            fr_low = (filter_role or "").strip().lower()
            pool = extra_tabs if (fr_low == "tab" and extra_tabs) else entries
            seen: set[str] = set()
            scored: list[tuple[int, int, str]] = []
            for idx, item in enumerate(pool):
                if filter_role and not self._role_matches(item, filter_role):
                    continue
                raw_txt = (item.get("label") or item.get("value") or "").strip()
                if not raw_txt:
                    continue
                low = raw_txt.lower()
                score = 0
                if q_norm in low or low in q_norm:
                    score += 60
                if q_tokens:
                    item_tokens = {t for t in _TOKEN_SPLIT_RE.split(low) if len(t) >= 2}
                    for qt in q_tokens:
                        if qt in item_tokens:
                            score += 20
                        elif any(qt in it or it in qt for it in item_tokens):
                            score += 10
                if score <= 0:
                    continue
                norm_r = str(item.get("norm_role") or simplify_role(item.get("role", ""), is_tab=bool(item.get("is_tab"))))
                if norm_r not in {"text", "heading"}:
                    score += 6
                eid = str(item.get("id") or "")
                desc = f'{eid + " " if eid else ""}{norm_r} "{raw_txt[:48]}"'
                if desc not in seen:
                    seen.add(desc)
                    scored.append((score, -idx, desc))
            scored.sort(reverse=True)
            return [d for _, _, d in scored[:limit]]

        strict = _run_search(role)
        if strict or not (role and role.strip()):
            return strict
        return _run_search(None)


def extract_url_candidate(entries: list[dict[str, Any]]) -> str | None:
    for item in entries:
        norm_r = str(item.get("norm_role") or simplify_role(item.get("role", ""), is_tab=bool(item.get("is_tab"))))
        if norm_r not in {"input", "combobox"}:
            continue
        b = item.get("bounds") or [0, 0, 0, 0]
        if len(b) >= 2 and int(b[1]) >= 120:
            continue
        raw = str(item.get("value") or "").replace("\n", " ").replace('"', "").strip()
        if not raw or " " in raw:
            continue
        low = raw.lower()
        has_scheme = low.startswith(("http://", "https://", "file://", "chrome://", "edge://", "vivaldi://", "about:"))
        looks_host = low.startswith("localhost") or ("." in raw and not raw.startswith(".") and not raw.endswith("."))
        if has_scheme or looks_host:
            return raw[:120]
    return None


def _format_single_ax_entry(
    item: dict[str, Any], sx: float, sy: float
) -> str:
    bx, by, bw, bh = item["bounds"]
    cx = int(round((bx + (bw * 0.5)) * sx))
    cy = int(round((by + (bh * 0.5)) * sy))
    role_txt = str(item.get("norm_role") or simplify_role(item.get("role", ""), is_tab=bool(item.get("is_tab"))))
    clean_label = item["label"].replace("\n", " ").replace('"', "'")[:64]
    clean_val = item["value"].replace("\n", " ").replace('"', "'")[:64]
    lbl_part = f' "{clean_label}"' if clean_label else ""
    val_part = f' val="{clean_val}"' if (not item.get("is_tab") and clean_val and clean_val != clean_label) else ""
    flags = (" sel" if item.get("selected") else "") + ("" if item.get("enabled", True) else " dis")
    return f'{item["id"]} {role_txt}{lbl_part}{val_part} @{cx},{cy}{flags}'


def format_ax_lines(
    entries: list[dict[str, Any]],
    win_size: tuple[int, int] | None = None,
    coord_space: tuple[int, int] | None = None,
) -> str:
    if not entries:
        return "(no accessible controls found; visual canvas/game)"
    sx = (float(coord_space[0]) / float(win_size[0])) if (win_size and coord_space and win_size[0] > 0) else 1.0
    sy = (float(coord_space[1]) / float(win_size[1])) if (win_size and coord_space and win_size[1] > 0) else 1.0
    return "\n".join(_format_single_ax_entry(item, sx, sy) for item in entries)


def format_ax_diff(
    prev: list[dict[str, Any]],
    curr: list[dict[str, Any]],
    win_size: tuple[int, int] | None = None,
    coord_space: tuple[int, int] | None = None,
) -> str | None:
    if not curr:
        return None
    sx = (float(coord_space[0]) / float(win_size[0])) if (win_size and coord_space and win_size[0] > 0) else 1.0
    sy = (float(coord_space[1]) / float(win_size[1])) if (win_size and coord_space and win_size[1] > 0) else 1.0

    def _sem_key(item: dict[str, Any]) -> str:
        role_txt = str(item.get("norm_role") or simplify_role(item.get("role", ""), is_tab=bool(item.get("is_tab"))))
        lbl = item.get("label", "").strip()
        rid = item.get("runtime_id", "")
        return f"{role_txt}|{lbl or rid or item.get('id', '')}"

    prev_map: dict[str, list[dict[str, Any]]] = {}
    for item in prev:
        prev_map.setdefault(_sem_key(item), []).append(item)

    added: list[str] = []
    changed: list[str] = []
    unchanged = 0
    for item in curr:
        key = _sem_key(item)
        bucket = prev_map.get(key)
        if not bucket:
            added.append("+ " + _format_single_ax_entry(item, sx, sy))
            continue
        old = bucket.pop(0)
        if not bucket:
            prev_map.pop(key, None)
        ob = old.get("bounds") or [0, 0, 0, 0]
        nb = item.get("bounds") or [0, 0, 0, 0]
        moved = abs(int(ob[0]) - int(nb[0])) > 16 or abs(int(ob[1]) - int(nb[1])) > 16
        if (
            old.get("value") != item.get("value")
            or bool(old.get("selected")) != bool(item.get("selected"))
            or bool(old.get("enabled", True)) != bool(item.get("enabled", True))
            or old.get("id") != item.get("id")
            or moved
        ):
            changed.append("~ " + _format_single_ax_entry(item, sx, sy))
        else:
            unchanged += 1

    removed: list[str] = []
    for leftover in prev_map.values():
        for old in leftover:
            role_txt = str(old.get("norm_role") or simplify_role(old.get("role", ""), is_tab=bool(old.get("is_tab"))))
            lbl = old.get("label", "").replace("\n", " ")[:48]
            removed.append(f'- {old.get("id", "?")} {role_txt} "{lbl}"')

    total_changes = len(added) + len(changed) + len(removed)
    if total_changes > max(20, int(len(curr) * 0.65)):
        return None
    header = f"--- AX DIFF (total={len(curr)} unchanged={unchanged}) ---"
    if total_changes == 0:
        return header + "\n(no AX changes)"
    return "\n".join([header, *added, *changed, *removed])
