#!/usr/bin/env python3
"""Window capture preparation, coord_space scaling, visual digests, and native collage rendering."""

from __future__ import annotations

import hashlib
import io
import os
import stat
from pathlib import Path
from typing import Any

from PIL import Image, ImageDraw

_ALLOWED_IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg"}


def _is_link_or_junction(path: Path, st: os.stat_result | None = None) -> bool:
    if st is not None and stat.S_ISLNK(st.st_mode):
        return True
    if os.path.islink(path):
        return True
    is_junc = getattr(os.path, "isjunction", None)
    if callable(is_junc):
        try:
            if is_junc(path):
                return True
        except OSError:
            pass
    if st is not None and os.name == "nt":
        reparse_tag = int(getattr(st, "st_reparse_tag", 0) or 0)
        if reparse_tag != 0:
            return True
    return False


def validate_safe_image_output_path(raw_path: str) -> Path:
    cleaned = str(raw_path or "").strip()
    if not cleaned or any(ch in cleaned for ch in ("\x00", "\r", "\n")):
        raise ValueError("Image output path must not be empty or contain control characters")
    # Make relative paths absolute without resolving symlinks or NTFS junctions so every ancestor is checked.
    candidate = Path(os.path.abspath(str(Path(cleaned).expanduser())))
    ext = candidate.suffix.lower()
    if ext not in _ALLOWED_IMAGE_EXTENSIONS:
        raise ValueError(f"Unsupported image extension {ext!r}; only .png, .jpg, and .jpeg are allowed")
    try:
        st = os.lstat(candidate)
        if _is_link_or_junction(candidate, st) or not stat.S_ISREG(st.st_mode):
            raise ValueError("Image output path must not be a symlink or special file")
    except FileNotFoundError:
        pass
    probe = candidate.parent
    while str(probe) and probe != probe.parent:
        try:
            pst = os.lstat(probe)
            if _is_link_or_junction(probe, pst):
                p_str = str(probe)
                if p_str not in {"/tmp", "/var", "/var/tmp", "/etc"}:
                    raise ValueError("Image output parent directory must not be a symlink or junction")
            elif not stat.S_ISDIR(pst.st_mode):
                raise ValueError("Image output parent path is not a directory")
        except FileNotFoundError:
            pass
        probe = probe.parent
    return candidate.resolve(strict=False)


def save_image_atomic(img: Image.Image, raw_path: str, quality: int = 85) -> Path:
    dest = validate_safe_image_output_path(raw_path)
    dest.parent.mkdir(parents=True, exist_ok=True)
    try:
        st = os.lstat(dest)
        if _is_link_or_junction(dest, st) or not stat.S_ISREG(st.st_mode):
            raise ValueError("Refusing to overwrite symlink or non-regular file")
    except FileNotFoundError:
        pass
    ext = dest.suffix.lower()
    tmp = dest.parent / f".cua_img_{os.getpid()}_{hashlib.sha256(str(dest).encode('utf-8')).hexdigest()[:8]}{ext}"
    try:
        if ext == ".png":
            img.save(tmp, format="PNG")
        else:
            rgb = img if img.mode == "RGB" else img.convert("RGB")
            rgb.save(tmp, format="JPEG", quality=quality, optimize=True)
        os.replace(tmp, dest)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    return dest


def compute_coord_space(bounds: list[int], max_edge: int) -> tuple[int, int]:
    rw = max(2.0, float(bounds[2]))
    rh = max(2.0, float(bounds[3]))
    ratio = min(1.0, float(max_edge) / max(rw, rh))
    tw = max(2, (int(rw * ratio) // 2) * 2)
    th = max(2, (int(rh * ratio) // 2) * 2)
    return (tw, th)


def mean_image_luma(img: Image.Image) -> float:
    thumb = img.convert("L").resize((16, 16))
    raw = thumb.tobytes()
    return (sum(raw) / float(len(raw))) if raw else 128.0


def compose_collage_image(tiles: list[tuple[Image.Image, str]], max_width: int = 1536) -> Image.Image:
    cols = 1 if len(tiles) <= 1 else (2 if len(tiles) <= 4 else 3)
    rows = (len(tiles) + cols - 1) // cols
    pad = 12
    hdr_h = 26
    first_w, first_h = max(1, tiles[0][0].width), max(1, tiles[0][0].height)
    avail_w = max(160, (max_width - pad * (cols + 1)) // cols)
    tile_w = min(first_w, avail_w)
    tile_h = max(90, int(round(first_h * (float(tile_w) / float(first_w)))))
    slot_h = hdr_h + tile_h
    total_w = pad + cols * (tile_w + pad)
    total_h = pad + rows * (slot_h + pad)

    canvas = Image.new("RGB", (total_w, total_h), (20, 22, 26))
    draw = ImageDraw.Draw(canvas)
    resampling = getattr(getattr(Image, "Resampling", Image), "LANCZOS", Image.LANCZOS)

    for idx, (tile_img, label) in enumerate(tiles):
        col = idx % cols
        row = idx // cols
        x = pad + col * (tile_w + pad)
        y = pad + row * (slot_h + pad)
        draw.rectangle([x, y, x + tile_w, y + hdr_h], fill=(31, 34, 41))
        draw.text((x + 8, y + 7), str(label)[:48], fill=(242, 245, 250))
        resized = tile_img.convert("RGB").resize((tile_w, tile_h), resampling)
        canvas.paste(resized, (x, y + hdr_h))
    return canvas


def capture_prepared_pil(
    cua_mod: Any,
    window_id: int,
    max_edge: int,
    crop: list[int] | None = None,
    target_coord_size: tuple[int, int] | None = None,
) -> Image.Image:
    img = cua_mod._capture_window_image(int(window_id))
    w, h = img.size
    if target_coord_size is not None and target_coord_size[0] > 0 and target_coord_size[1] > 0:
        new_w, new_h = int(target_coord_size[0]), int(target_coord_size[1])
    else:
        longest = max(w, h)
        if longest > max_edge and longest > 0:
            scale = float(max_edge) / float(longest)
            new_w = max(2, (int(round(w * scale)) // 2) * 2)
            new_h = max(2, (int(round(h * scale)) // 2) * 2)
        else:
            new_w, new_h = w, h

    resampling = getattr(getattr(Image, "Resampling", Image), "LANCZOS", Image.LANCZOS)
    # Crop in source pixel space before resizing so zoomed crops avoid resampling the full frame
    if crop and len(crop) == 4 and new_w > 0 and new_h > 0:
        cx, cy, cw, ch = [int(v) for v in crop]
        left = max(0, min(new_w - 1, cx))
        top = max(0, min(new_h - 1, cy))
        right = max(left + 1, min(new_w, cx + cw))
        bottom = max(top + 1, min(new_h, cy + ch))
        out_w, out_h = right - left, bottom - top
        if cw >= 2 and ch >= 2 and out_w >= 1 and out_h >= 1:
            sx = float(w) / float(new_w)
            sy = float(h) / float(new_h)
            s_left = max(0, min(w - 1, int(left * sx)))
            s_top = max(0, min(h - 1, int(top * sy)))
            s_right = max(s_left + 1, min(w, int(round(right * sx))))
            s_bottom = max(s_top + 1, min(h, int(round(bottom * sy))))
            sub = img.crop((s_left, s_top, s_right, s_bottom))
            if sub.size != (out_w, out_h):
                sub = sub.resize((out_w, out_h), resampling)
            return sub

    if new_w != w or new_h != h:
        img = img.resize((new_w, new_h), resampling)
    return img


def _gray64_bytes(img: Image.Image) -> bytes:
    return img.convert("L").resize((64, 64)).tobytes()


def _is_uniform_flat_gray64(raw: bytes) -> bool:
    side = 64
    if len(raw) != side * side:
        return False
    hist = [0] * 256
    total = 0
    for y in range(6, side - 6, 2):
        row_off = y * side
        for x in range(6, side - 6, 2):
            hist[raw[row_off + x]] += 1
            total += 1
    if total <= 0:
        return False
    acc = 0
    half = total // 2
    med = 0
    for v, cnt in enumerate(hist):
        acc += cnt
        if acc > half:
            med = v
            break
    lo = max(0, med - 6)
    hi = min(255, med + 6)
    near = sum(hist[lo : hi + 1])
    return (near * 100) >= (total * 92)


def image_visual_digest(img: Image.Image) -> bytes:
    return hashlib.sha256(_gray64_bytes(img)).digest()


def is_uniform_flat_image(img: Image.Image) -> bool:
    """Detect nearly solid/blank or crashed renderer frames, ignoring thin outer borders."""
    return _is_uniform_flat_gray64(_gray64_bytes(img))


def encode_pil_to_jpeg(img: Image.Image, quality: int = 72) -> bytes:
    buf = io.BytesIO()
    rgb = img if img.mode == "RGB" else img.convert("RGB")
    rgb.save(buf, format="JPEG", quality=quality, optimize=True)
    return buf.getvalue()


def capture_jpeg_and_digest(
    cua_mod: Any,
    window_id: int,
    max_edge: int,
    crop: list[int] | None = None,
    save_path: str | None = None,
    target_coord_size: tuple[int, int] | None = None,
) -> tuple[bytes, int, int, str, str | None, bytes, bool]:
    img = capture_prepared_pil(
        cua_mod,
        window_id,
        max_edge,
        crop=crop,
        target_coord_size=target_coord_size,
    )
    out_w, out_h = img.size
    rgb = img if img.mode == "RGB" else img.convert("RGB")
    gray64 = _gray64_bytes(rgb)
    visual_digest = hashlib.sha256(gray64).digest()
    is_flat = _is_uniform_flat_gray64(gray64)
    saved_resolved: str | None = None
    if save_path:
        saved_resolved = str(save_image_atomic(img if Path(save_path).suffix.lower() == ".png" else rgb, save_path, quality=85))
    return (encode_pil_to_jpeg(rgb, quality=72), out_w, out_h, "printwindow", saved_resolved, visual_digest, is_flat)


def quick_visual_digest(cua_mod: Any, window_id: int) -> bytes | None:
    try:
        img = cua_mod._capture_window_image(int(window_id))
        return image_visual_digest(img)
    except Exception:
        return None
