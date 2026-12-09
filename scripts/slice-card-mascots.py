#!/usr/bin/env python3
"""Slice a 4-character horizontal sprite sheet (Codex, Claude, Gemini, DeepSeek)
into upper-body transparent PNGs for NotchHarbor's Assets.xcassets CardMascot imagesets.

Usage:
  python3 scripts/slice-card-mascots.py /path/to/四人纯白漫画线稿.png
  python3 scripts/slice-card-mascots.py /path/to/sheet.png --upper-ratio 0.62
  python3 scripts/slice-card-mascots.py /path/to/sheet.png --full-body
  python3 scripts/slice-card-mascots.py /path/to/sheet.png --color
"""
from __future__ import annotations

import argparse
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


def remove_white_bg_color(img: Image.Image) -> Image.Image:
    """Remove near-white studio background while preserving soft colors."""
    rgba = img.convert("RGBA")
    px = rgba.load()
    w, h = rgba.size
    for y in range(h):
        for x in range(w):
            r, g, b, a = px[x, y]
            if r >= 248 and g >= 248 and b >= 248:
                px[x, y] = (r, g, b, 0)
            elif r >= 238 and g >= 238 and b >= 238:
                dist = (248 - min(r, g, b)) / 10.0
                px[x, y] = (r, g, b, int(a * min(1.0, max(0.0, dist))))
    return rgba


def apply_bottom_feather(rgba: Image.Image, fade_fraction: float = 0.18) -> Image.Image:
    """Softly dissolve the bottom edge of an upper-body bust so it blends seamlessly into the card."""
    if fade_fraction <= 0.0:
        return rgba
    out = rgba.copy()
    px = out.load()
    w, h = out.size
    fade_h = max(1, int(round(h * fade_fraction)))
    fade_start = h - fade_h
    for y in range(fade_start, h):
        t = (y - fade_start) / float(fade_h)
        # Smoothstep falloff from 1.0 -> 0.0
        keep = 1.0 - (t * t * (3.0 - 2.0 * t))
        for x in range(w):
            r, g, b, a = px[x, y]
            if a > 0:
                px[x, y] = (r, g, b, int(round(a * keep)))
    return out


def find_four_slices(rgba: Image.Image, upper_body: bool, upper_ratio: float) -> list[Image.Image]:
    """Split into 4 vertical regions using alpha projections (falls back to equal quarters)."""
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

    # Merge tiny gaps inside a character until we have <= 4 spans
    while len(spans) > 4:
        best_i = min(range(len(spans) - 1), key=lambda i: spans[i + 1][0] - spans[i][1])
        spans[best_i : best_i + 2] = [(spans[best_i][0], spans[best_i + 1][1])]

    if len(spans) != 4:
        q = w / 4.0
        spans = [(int(i * q), int((i + 1) * q)) for i in range(4)]

    results: list[Image.Image] = []
    for x0, x1 in spans:
        crop = rgba.crop((x0, 0, x1, h))
        bbox = crop.getbbox()
        if bbox:
            pad = 8
            bx0 = max(0, bbox[0] - pad)
            by0 = max(0, bbox[1] - pad)
            bx1 = min(crop.width, bbox[2] + pad)
            by1 = min(crop.height, bbox[3] + pad)
            crop = crop.crop((bx0, by0, bx1, by1))

        if upper_body:
            # Keep the top portion (head, shoulders, upper torso & iconic hand props)
            bust_h = max(64, int(round(crop.height * upper_ratio)))
            crop = crop.crop((0, 0, crop.width, min(crop.height, bust_h)))
            # Re-tighten horizontally after removing lower skirt/hair width
            ubox = crop.getbbox()
            if ubox:
                pad_x = 6
                crop = crop.crop((max(0, ubox[0] - pad_x), 0, min(crop.width, ubox[2] + pad_x), crop.height))
            crop = apply_bottom_feather(crop, fade_fraction=0.18)

        # Normalize to crisp Retina width (~560px)
        target_w = 560
        if crop.width > target_w:
            target_h = max(1, int(round(crop.height * (target_w / float(crop.width)))))
            crop = crop.resize((target_w, target_h), Image.Resampling.LANCZOS)

        results.append(crop)
    return results


def main() -> int:
    parser = argparse.ArgumentParser(description="Slice 4-character sheet into NotchHarbor CardMascot assets.")
    parser.add_argument("sheet", help="Path to the 4-character horizontal PNG sheet")
    parser.add_argument("--color", action="store_true", help="Keep original colors instead of template line-art")
    parser.add_argument("--full-body", action="store_true", help="Keep full height instead of upper-body bust crop")
    parser.add_argument("--upper-ratio", type=float, default=0.62, help="Upper-body height ratio (default: 0.62)")
    args = parser.parse_args()

    src = Path(args.sheet).expanduser().resolve()
    if not src.is_file():
        sys.stderr.write(f"File not found: {src}\n")
        return 1

    repo_root = Path(__file__).resolve().parent.parent
    assets_root = repo_root / "boringNotch" / "Assets.xcassets"

    img = Image.open(src)
    processed = remove_white_bg_color(img) if args.color else remove_white_bg_to_template(img)
    slices = find_four_slices(processed, upper_body=not args.full_body, upper_ratio=max(0.35, min(0.95, args.upper_ratio)))

    for name, piece in zip(TARGETS, slices):
        imageset = assets_root / f"{name}.imageset"
        imageset.mkdir(parents=True, exist_ok=True)
        out_png = imageset / f"{name}.png"
        piece.save(out_png, "PNG")

        contents = {
            "images": [{"filename": f"{name}.png", "idiom": "universal"}],
            "info": {"author": "xcode", "version": 1},
            "properties": {
                "template-rendering-intent": "original" if args.color else "template"
            },
        }
        (imageset / "Contents.json").write_text(
            json.dumps(contents, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
        )
        mode_tag = "color" if args.color else "template"
        crop_tag = "full" if args.full_body else f"upper({args.upper_ratio:.2f})"
        print(f"Wrote {out_png} ({piece.width}x{piece.height}, mode={mode_tag}, crop={crop_tag})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
