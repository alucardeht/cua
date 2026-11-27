#!/usr/bin/env python3
"""Window capture preparation, coord_space scaling, visual digests, and native collage rendering."""

from __future__ import annotations

import hashlib
import io
from pathlib import Path
from typing import Any

from PIL import Image, ImageDraw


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
    if new_w != w or new_h != h:
        resampling = getattr(getattr(Image, "Resampling", Image), "LANCZOS", Image.LANCZOS)
        img = img.resize((new_w, new_h), resampling)
    if crop and len(crop) == 4:
        cx, cy, cw, ch = [int(v) for v in crop]
        left = max(0, min(img.width - 1, cx))
        top = max(0, min(img.height - 1, cy))
        right = max(left + 1, min(img.width, cx + cw))
        bottom = max(top + 1, min(img.height, cy + ch))
        if cw >= 2 and ch >= 2:
            img = img.crop((left, top, right, bottom))
    return img


def image_visual_digest(img: Image.Image) -> bytes:
    thumb = img.convert("L").resize((64, 64))
    return hashlib.sha256(thumb.tobytes()).digest()


def is_uniform_flat_image(img: Image.Image) -> bool:
    """Detect nearly solid/blank or crashed renderer frames, ignoring thin outer borders."""
    side = 32
    raw = img.convert("L").resize((side, side)).tobytes()
    inner = [raw[y * side + x] for y in range(3, side - 3) for x in range(3, side - 3)]
    if not inner:
        return False
    med = sorted(inner)[len(inner) // 2]
    near = sum(1 for px in inner if abs(px - med) <= 6)
    return (near * 100) >= (len(inner) * 92)


def encode_pil_to_jpeg(img: Image.Image, quality: int = 72) -> bytes:
    buf = io.BytesIO()
    img.convert("RGB").save(buf, format="JPEG", quality=quality, optimize=True)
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
    rgb = img.convert("RGB")
    visual_digest = image_visual_digest(rgb)
    is_flat = is_uniform_flat_image(rgb)
    saved_resolved: str | None = None
    if save_path:
        dest = Path(save_path).expanduser().resolve()
        dest.parent.mkdir(parents=True, exist_ok=True)
        if dest.suffix.lower() == ".png":
            img.save(dest, format="PNG")
        else:
            rgb.save(dest, format="JPEG", quality=85, optimize=True)
        saved_resolved = str(dest)
    return (encode_pil_to_jpeg(rgb, quality=72), out_w, out_h, "printwindow", saved_resolved, visual_digest, is_flat)


def quick_visual_digest(cua_mod: Any, window_id: int) -> bytes | None:
    try:
        img = cua_mod._capture_window_image(int(window_id))
        return image_visual_digest(img)
    except Exception:
        return None
