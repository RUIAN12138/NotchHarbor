#!/usr/bin/env python3
"""
将 4 格横向二创人物合图（顺序：GPT | Claude | Gemini | DeepSeek）
自动裁切去边框与顶部标题，导入到 boringNotch/Assets.xcassets/CardMascot*.imageset/。

用法：
    python3 scripts/import-card-mascots.py /path/to/your-4panel-image.png
"""
import json
import os
import subprocess
import sys

ASSETS_ROOT = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "boringNotch",
    "Assets.xcassets",
)

PANELS = [
    "CardMascotCodex",     # 1: GPT
    "CardMascotClaude",    # 2: Claude
    "CardMascotGemini",    # 3: Gemini (AGY)
    "CardMascotDeepSeek",  # 4: DeepSeek
]

SWIFT_CROPPER = r'''
import AppKit
import Foundation

let args = CommandLine.arguments
guard args.count >= 3 else {
    fputs("Usage: swift cropper <src> <assetsRoot>\n", stderr)
    exit(1)
}
let srcPath = args[1]
let assetsRoot = args[2]
let names = ["CardMascotCodex", "CardMascotClaude", "CardMascotGemini", "CardMascotDeepSeek"]

guard let srcImg = NSImage(contentsOfFile: srcPath),
      let cgImg = srcImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Failed to load image: \(srcPath)\n", stderr)
    exit(1)
}

let w = CGFloat(cgImg.width)
let h = CGFloat(cgImg.height)
let panelW = w / 4.0

for (idx, name) in names.enumerated() {
    // 裁掉左右边框(各 3.5%)、顶部标题栏(12.5%)、底部边框(4%)，仅保留清晰的人物主体
    let cropX = panelW * CGFloat(idx) + panelW * 0.035
    let cropY = h * 0.125
    let cropW = panelW * 0.93
    let cropH = h * 0.835
    let rect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH).integral
    guard let cropped = cgImg.cropping(to: rect) else { continue }

    // 统一缩放到宽 420px 的高清晰度 PNG
    let targetW = 420
    let targetH = Int(round(CGFloat(targetW) * rect.height / max(1, rect.width)))
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: targetW,
        pixelsHigh: targetH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { continue }

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    nsCtx.imageInterpolation = .high
    nsCtx.cgContext.draw(cropped, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
    NSGraphicsContext.restoreGraphicsState()

    let dir = "\(assetsRoot)/\(name).imageset"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
    let contents = """
    {
      "images" : [
        {
          "filename" : "\(name).png",
          "idiom" : "universal"
        }
      ],
      "info" : {
        "author" : "xcode",
        "version" : 1
      }
    }
    """
    try? contents.write(toFile: "\(dir)/Contents.json", atomically: true, encoding: .utf8)
    print("Imported \(name) (\(targetW)x\(targetH))")
}
'''

def main():
    if len(sys.argv) < 2:
        print("用法: python3 scripts/import-card-mascots.py <你的四格二创图片路径>")
        sys.exit(1)
    src = os.path.abspath(os.path.expanduser(sys.argv[1]))
    if not os.path.isfile(src):
        print(f"找不到图片文件: {src}")
        sys.exit(1)
    proc = subprocess.run(["swift", "-", src, ASSETS_ROOT], input=SWIFT_CROPPER, text=True)
    sys.exit(proc.returncode)

if __name__ == "__main__":
    main()
