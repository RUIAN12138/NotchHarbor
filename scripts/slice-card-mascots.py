#!/usr/bin/env python3
"""Slice 4-character horizontal sprite sheets (Codex, Claude, Gemini, DeepSeek)
into aligned line-art + optional subtle color PNGs for NotchHarbor's Assets.xcassets.

Usage:
  # Recommended: paired line-art + color sheets (pixel-aligned, subtle color tint under metallic lines)
  python3 scripts/slice-card-mascots.py "/path/to/lineart.png" --color-sheet "/path/to/color.png"

  # Line-art only (default 78% upper+mid body):
  python3 scripts/slice-card-mascots.py "/path/to/lineart.png"

  # Color only:
  python3 scripts/slice-card-mascots.py "/path/to/color.png" --color
"""
from __future__ import annotations

import argparse
from collections import deque
import json
from pathlib import Path
import sys

try:
    from PIL import Image
except ImportError:
    sys.stderr.write("Pillow is required: python3 -m pip install pillow\n")
    sys.exit(1)


TARGETS = [
    "CardMascotCodex",
    "CardMascotClaude",
    "CardMascotGemini",
    "CardMascotDeepSeek",
]


def remove_white_bg_to_template(img: Image.Image) -> Image.Image:
    """Convert white-background black line art to pure white strokes on transparent alpha."""
    rgba = img.convert("RGBA")
    px = rgba.load()
    w, h = rgba.size
    for y in range(h):
        for x in range(w):
            r, g, b, a = px[x, y]
            lum = (0.299 * r + 0.587 * g + 0.114 * b) / 255.0
            if lum >= 0.94:
                px[x, y] = (255, 255, 255, 0)
            else:
                raw_ink = max(0.0, min(1.0, (0.94 - lum) / 0.74))
                alpha = int(min(255.0, max(0.0, (raw_ink ** 0.80) * 255.0)) * (a / 255.0))
                px[x, y] = (255, 255, 255, alpha)
    return rgba


def remove_outer_white_bg_color(img: Image.Image) -> Image.Image:
    """Remove exterior white studio background via border flood-fill, preserving white clothes/details inside."""
    rgba = img.convert("RGBA")
    w, h = rgba.size
    px = rgba.load()

    def is_bg_like(x: int, y: int) -> bool:
        r, g, b, a = px[x, y]
        if a < 16:
            return True
        return r >= 238 and g >= 238 and b >= 238

    visited = bytearray(w * h)
    q: deque[tuple[int, int]] = deque()

    for x in range(w):
        for y in (0, h - 1):
            if is_bg_like(x, y) and not visited[y * w + x]:
                visited[y * w + x] = 1
                q.append((x, y))
    for y in range(h):
        for x in (0, w - 1):
            if is_bg_like(x, y) and not visited[y * w + x]:
                visited[y * w + x] = 1
                q.append((x, y))

    while q:
        cx, cy = q.popleft()
        r, g, b, _ = px[cx, cy]
        px[cx, cy] = (r, g, b, 0)
        for nx, ny in ((cx - 1, cy), (cx + 1, cy), (cx, cy - 1), (cx, cy + 1)):
            if 0 <= nx < w and 0 <= ny < h:
                idx = ny * w + nx
                if not visited[idx] and is_bg_like(nx, ny):
                    visited[idx] = 1
                    q.append((nx, ny))

    # Soften 1px halo adjacent to removed background
    for y in range(1, h - 1):
        for x in range(1, w - 1):
            if visited[y * w + x]:
                continue
            r, g, b, a = px[x, y]
            if a == 0:
                continue
            if r >= 224 and g >= 224 and b >= 224:
                if (
                    visited[y * w + (x - 1)]
                    or visited[y * w + (x + 1)]
                    or visited[(y - 1) * w + x]
                    or visited[(y + 1) * w + x]
                ):
                    lum = (0.299 * r + 0.587 * g + 0.114 * b)
                    keep = max(0.0, min(1.0, (244.0 - lum) / 24.0))
                    px[x, y] = (r, g, b, int(round(a * keep)))
    return rgba


def apply_bottom_feather(rgba: Image.Image, fade_fraction: float = 0.16) -> Image.Image:
    """Softly dissolve the bottom edge so the portrait blends seamlessly into the card."""
    if fade_fraction <= 0.0:
        return rgba
    out = rgba.copy()
    px = out.load()
    w, h = out.size
    fade_h = max(1, int(round(h * fade_fraction)))
    fade_start = h - fade_h
    for y in range(fade_start, h):
        t = (y - fade_start) / float(fade_h)
        keep = 1.0 - (t * t * (3.0 - 2.0 * t))
        for x in range(w):
            r, g, b, a = px[x, y]
            if a > 0:
                px[x, y] = (r, g, b, int(round(a * keep)))
    return out


def find_four_crop_boxes(rgba: Image.Image, upper_body: bool, upper_ratio: float) -> list[tuple[int, int, int, int]]:
    """Compute exact (x0, y0, x1, y1) crop boxes for the 4 characters on the sheet."""
    w, h = rgba.size
    alpha = rgba.getchannel("A")
    px = alpha.load()
    col_has_ink = [any(px[x, y] > 18 for y in range(0, h, 2)) for x in range(w)]

    spans: list[tuple[int, int]] = []
    start = None
    for x, active in enumerate(col_has_ink):
        if active and start is None:
            start = x
        elif not active and start is not None:
            if x - start >= max(20, w // 25):
                spans.append((start, x))
            start = None
    if start is not None and w - start >= max(20, w // 25):
        spans.append((start, w))

    while len(spans) > 4:
        best_i = min(range(len(spans) - 1), key=lambda i: spans[i + 1][0] - spans[i][1])
        spans[best_i : best_i + 2] = [(spans[best_i][0], spans[best_i + 1][1])]

    if len(spans) != 4:
        q = w / 4.0
        spans = [(int(i * q), int((i + 1) * q)) for i in range(4)]

    boxes: list[tuple[int, int, int, int]] = []
    for sx0, sx1 in spans:
        sub = rgba.crop((sx0, 0, sx1, h))
        bbox = sub.getbbox()
        if bbox:
            pad = 8
            bx0 = max(0, sx0 + bbox[0] - pad)
            by0 = max(0, bbox[1] - pad)
            bx1 = min(w, sx0 + bbox[2] + pad)
            by1 = min(h, bbox[3] + pad)
        else:
            bx0, by0, bx1, by1 = sx0, 0, sx1, h

        if upper_body:
            bust_h = max(64, int(round((by1 - by0) * upper_ratio)))
            by1 = min(by1, by0 + bust_h)
            ubox = rgba.crop((bx0, by0, bx1, by1)).getbbox()
            if ubox:
                pad_x = 6
                nbx0 = max(bx0, bx0 + ubox[0] - pad_x)
                nbx1 = min(bx1, bx0 + ubox[2] + pad_x)
                bx0, bx1 = nbx0, nbx1

        boxes.append((bx0, by0, bx1, by1))
    return boxes


def crop_and_finalize(rgba: Image.Image, box: tuple[int, int, int, int], feather: bool) -> Image.Image:
    piece = rgba.crop(box)
    if feather:
        piece = apply_bottom_feather(piece, fade_fraction=0.16)
    target_w = 560
    if piece.width > target_w:
        target_h = max(1, int(round(piece.height * (target_w / float(piece.width)))))
        piece = piece.resize((target_w, target_h), Image.Resampling.LANCZOS)
    return piece


def write_imageset(assets_root: Path, name: str, piece: Image.Image, is_template: bool) -> Path:
    imageset = assets_root / f"{name}.imageset"
    imageset.mkdir(parents=True, exist_ok=True)
    out_png = imageset / f"{name}.png"
    piece.save(out_png, "PNG")
    contents = {
        "images": [{"filename": f"{name}.png", "idiom": "universal"}],
        "info": {"author": "xcode", "version": 1},
        "properties": {
            "template-rendering-intent": "template" if is_template else "original"
        },
    }
    (imageset / "Contents.json").write_text(
        json.dumps(contents, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    return out_png


def main() -> int:
    parser = argparse.ArgumentParser(description="Slice 4-character sheet(s) into NotchHarbor CardMascot assets.")
    parser.add_argument("sheet", help="Path to the primary 4-character PNG sheet (line-art by default)")
    parser.add_argument("--color-sheet", default=None, help="Optional paired color sheet to export aligned CardMascot*Color assets")
    parser.add_argument("--color", action="store_true", help="Treat primary sheet as color-only instead of template line-art")
    parser.add_argument("--full-body", action="store_true", help="Keep full height instead of upper+mid body crop")
    parser.add_argument("--upper-ratio", type=float, default=0.78, help="Body height ratio to keep from top (default: 0.78)")
    args = parser.parse_args()

    src = Path(args.sheet).expanduser().resolve()
    if not src.is_file():
        sys.stderr.write(f"File not found: {src}\n")
        return 1

    repo_root = Path(__file__).resolve().parent.parent
    assets_root = repo_root / "boringNotch" / "Assets.xcassets"

    upper_body = not args.full_body
    ratio = max(0.35, min(1.0, args.upper_ratio))

    primary_img = Image.open(src)
    primary_rgba = remove_outer_white_bg_color(primary_img) if args.color else remove_white_bg_to_template(primary_img)
    boxes = find_four_crop_boxes(primary_rgba, upper_body=upper_body, upper_ratio=ratio)

    for name, box in zip(TARGETS, boxes):
        piece = crop_and_finalize(primary_rgba, box, feather=upper_body)
        out_png = write_imageset(assets_root, name, piece, is_template=not args.color)
        mode_tag = "color" if args.color else "template"
        crop_tag = "full" if args.full_body else f"body({ratio:.2f})"
        print(f"Wrote {out_png} ({piece.width}x{piece.height}, mode={mode_tag}, crop={crop_tag})")

    if args.color_sheet:
        color_src = Path(args.color_sheet).expanduser().resolve()
        if not color_src.is_file():
            sys.stderr.write(f"Color sheet not found: {color_src}\n")
            return 1
        color_img = Image.open(color_src)
        if color_img.size != primary_img.size:
            color_img = color_img.resize(primary_img.size, Image.Resampling.LANCZOS)
        color_rgba = remove_outer_white_bg_color(color_img)
        for name, box in zip(TARGETS, boxes):
            piece = crop_and_finalize(color_rgba, box, feather=upper_body)
            out_png = write_imageset(assets_root, f"{name}Color", piece, is_template=False)
            print(f"Wrote {out_png} ({piece.width}x{piece.height}, mode=color-underlay, crop=aligned)")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
