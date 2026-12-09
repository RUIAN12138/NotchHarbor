#!/usr/bin/env python3
"""Slice a 4-character horizontal sprite sheet (Codex, Claude, Gemini, DeepSeek)
into transparent PNGs for NotchHarbor's Assets.xcassets CardMascot imagesets.

Usage:
  python3 scripts/slice-card-mascots.py /path/to/四角色清晰线稿资产表-2.png [--color]
"""
from __future__ import annotations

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
    """Convert white-background line art to pure black strokes on transparent alpha."""
    rgba = img.convert("RGBA")
    px = rgba.load()
    w, h = rgba.size
    for y in range(h):
        for x in range(w):
            r, g, b, a = px[x, y]
            lum = 0.299 * r + 0.587 * g + 0.114 * b
            if lum >= 242:
                px[x, y] = (0, 0, 0, 0)
            else:
                # Crisp anti-aliased alpha proportional to stroke darkness
                alpha = int(min(255, max(0, (242.0 - lum) / 200.0 * 255.0)) * (a / 255.0))
                px[x, y] = (0, 0, 0, alpha)
    return rgba


def remove_white_bg_color(img: Image.Image) -> Image.Image:
    """Remove near-white studio background while preserving soft paper-cut colors."""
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


def find_four_slices(rgba: Image.Image) -> list[Image.Image]:
    """Split into 4 vertical regions using alpha projections (falls back to equal quarters)."""
    w, h = rgba.size
    alpha = rgba.getchannel("A")
    px = alpha.load()
    col_has_ink = [any(px[x, y] > 16 for y in range(0, h, 2)) for x in range(w)]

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
        results.append(crop)
    return results


def main() -> int:
    if len(sys.argv) < 2:
        sys.stderr.write("Usage: python3 scripts/slice-card-mascots.py <sheet.png> [--color]\n")
        return 1
    src = Path(sys.argv[1]).expanduser().resolve()
    color_mode = "--color" in sys.argv[2:]
    if not src.is_file():
        sys.stderr.write(f"File not found: {src}\n")
        return 1

    repo_root = Path(__file__).resolve().parent.parent
    assets_root = repo_root / "boringNotch" / "Assets.xcassets"

    img = Image.open(src)
    processed = remove_white_bg_color(img) if color_mode else remove_white_bg_to_template(img)
    slices = find_four_slices(processed)

    for name, piece in zip(TARGETS, slices):
        imageset = assets_root / f"{name}.imageset"
        imageset.mkdir(parents=True, exist_ok=True)
        out_png = imageset / f"{name}.png"
        piece.save(out_png, "PNG")

        contents = {
            "images": [{"filename": f"{name}.png", "idiom": "universal"}],
            "info": {"author": "xcode", "version": 1},
            "properties": {
                "template-rendering-intent": "original" if color_mode else "template"
            },
        }
        (imageset / "Contents.json").write_text(
            json.dumps(contents, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
        )
        print(f"Wrote {out_png} ({piece.width}x{piece.height}, mode={'color' if color_mode else 'template'})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
