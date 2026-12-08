#!/usr/bin/env python3
"""
将你的二创人物合图自动裁切并导入到 boringNotch/Assets.xcassets/CardMascot*.imageset/：
- 支持 5列×2行 图（上排彩图 + 下排纯线稿：GPT | Claude | Gemini | Grok | DeepSeek）：
  自动提取下排纯线稿，将白底转为 100% 透明、黑线转为高精度模板水印 PNG！
- 也兼容 4列×1行 彩图（GPT | Claude | Gemini | DeepSeek）。

用法：
    python3 scripts/import-card-mascots.py /path/to/your-image.png
"""
import os
import subprocess
import sys

ASSETS_ROOT = os.path.join(
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
    "boringNotch",
    "Assets.xcassets",
)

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

guard let srcImg = NSImage(contentsOfFile: srcPath),
      let cgImg = srcImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Failed to load image: \(srcPath)\n", stderr)
    exit(1)
}

let w = CGFloat(cgImg.width)
let h = CGFloat(cgImg.height)
let aspect = w / max(1, h)

// 5列×2行（宽长比约 2.7~3.2，或高度接近单格×2）：使用下排纯线稿（列 0=GPT, 1=Claude, 2=Gemini, 4=DeepSeek）
let isFiveByTwo = aspect < 2.85 && aspect > 2.1

let jobs: [(name: String, rect: CGRect, convertLineArtToTemplate: Bool)]
if isFiveByTwo {
    let colW = w / 5.0
    let rowH = h / 2.0
    let mapping: [(String, Int)] = [
        ("CardMascotCodex", 0),     // GPT
        ("CardMascotClaude", 1),    // Claude
        ("CardMascotGemini", 2),    // Gemini (AGY)
        ("CardMascotDeepSeek", 4),  // DeepSeek
    ]
    jobs = mapping.map { name, col in
        // 裁切下排线稿，去掉四周花边装饰框
        let rect = CGRect(
            x: colW * CGFloat(col) + colW * 0.055,
            y: rowH + rowH * 0.055,
            width: colW * 0.89,
            height: rowH * 0.89
        ).integral
        return (name, rect, true)
    }
} else {
    let colW = w / 4.0
    let mapping: [(String, Int)] = [
        ("CardMascotCodex", 0),
        ("CardMascotClaude", 1),
        ("CardMascotGemini", 2),
        ("CardMascotDeepSeek", 3),
    ]
    jobs = mapping.map { name, col in
        let rect = CGRect(
            x: colW * CGFloat(col) + colW * 0.035,
            y: h * 0.125,
            width: colW * 0.93,
            height: h * 0.835
        ).integral
        return (name, rect, false)
    }
}

for job in jobs {
    guard let cropped = cgImg.cropping(to: job.rect) else { continue }
    let targetW = 480
    let targetH = Int(round(CGFloat(targetW) * job.rect.height / max(1, job.rect.width)))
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

    if job.convertLineArtToTemplate, let data = rep.bitmapData {
        // 将白底黑线稿转换为 100% 透明底 + 锐利纯白线稿模板（适配深色/浅色卡片）
        let bpr = rep.bytesPerRow
        for y in 0..<targetH {
            for x in 0..<targetW {
                let offset = y * bpr + x * 4
                let r = Double(data[offset]) / 255.0
                let g = Double(data[offset + 1]) / 255.0
                let b = Double(data[offset + 2]) / 255.0
                let luma = 0.299 * r + 0.587 * g + 0.114 * b
                // 过滤近白底噪，增强细腻发丝线条对比度
                let rawInk = max(0.0, min(1.0, (0.94 - luma) / 0.72))
                let alpha = UInt8(max(0.0, min(255.0, pow(rawInk, 0.78) * 255.0)))
                data[offset] = 255
                data[offset + 1] = 255
                data[offset + 2] = 255
                data[offset + 3] = alpha
            }
        }
    }

    let dir = "\(assetsRoot)/\(job.name).imageset"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "\(dir)/\(job.name).png"))
    }
    let templateProp = job.convertLineArtToTemplate
        ? ",\n  \"properties\" : {\n    \"template-rendering-intent\" : \"template\"\n  }"
        : ""
    let contents = """
    {
      "images" : [
        {
          "filename" : "\(job.name).png",
          "idiom" : "universal"
        }
      ],
      "info" : {
        "author" : "xcode",
        "version" : 1
      }\(templateProp)
    }
    """
    try? contents.write(toFile: "\(dir)/Contents.json", atomically: true, encoding: .utf8)
    print("Imported \(job.name) (\(targetW)x\(targetH), template=\(job.convertLineArtToTemplate))")
}
'''

def main():
    if len(sys.argv) < 2:
        print("用法: python3 scripts/import-card-mascots.py <你的二创图片路径>")
        sys.exit(1)
    src = os.path.abspath(os.path.expanduser(sys.argv[1]))
    if not os.path.isfile(src):
        print(f"找不到图片文件: {src}")
        sys.exit(1)
    proc = subprocess.run(["swift", "-", src, ASSETS_ROOT], input=SWIFT_CROPPER, text=True)
    sys.exit(proc.returncode)

if __name__ == "__main__":
    main()
