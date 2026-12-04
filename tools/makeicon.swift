//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import AppKit

// BiliTV app icon: white rounded square, bilibili-pink TV glyph —
// Apple-native style. Drawn in a 1024 design space, exported at every
// iconset size. Usage: swift makeicon.swift <output iconset dir>

let pink = NSColor(red: 0.984, green: 0.447, blue: 0.600, alpha: 1) // #FB7299

func drawIcon(size: CGFloat) -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    defer { img.unlockFocus() }
    NSAffineTransform(transform: AffineTransform(scale: size / 1024)).concat()

    // White tile (macOS icon grid: 824 of 1024, big corner radius).
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
                            xRadius: 186, yRadius: 186)
    NSColor.white.setFill()
    tile.fill()
    NSColor(calibratedWhite: 0, alpha: 0.08).setStroke()
    tile.lineWidth = 2
    tile.stroke()

    pink.setFill()
    pink.setStroke()

    // Antennae with ball tips.
    for (x1, x2) in [(392.0, 316.0), (632.0, 708.0)] {
        let line = NSBezierPath()
        line.move(to: NSPoint(x: x1, y: 660))
        line.line(to: NSPoint(x: x2, y: 800))
        line.lineWidth = 38
        line.lineCapStyle = .round
        line.stroke()
        let tip = NSBezierPath(ovalIn: NSRect(x: x2 - 27, y: 800 - 27, width: 54, height: 54))
        tip.fill()
    }

    // TV body.
    let body = NSBezierPath(roundedRect: NSRect(x: 262, y: 348, width: 500, height: 324),
                            xRadius: 66, yRadius: 66)
    body.fill()

    // Face: two bar eyes and a small line mouth, in white.
    NSColor.white.setFill()
    for x in [390.0, 596.0] {
        let eye = NSBezierPath(roundedRect: NSRect(x: x, y: 462, width: 38, height: 88),
                               xRadius: 19, yRadius: 19)
        eye.fill()
    }
    let mouth = NSBezierPath(roundedRect: NSRect(x: 468, y: 404, width: 88, height: 30),
                             xRadius: 15, yRadius: 15)
    mouth.fill()
    return img
}

func writePNG(_ img: NSImage, to path: String) {
    guard let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let data = rep.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write("png failed: \(path)\n".data(using: .utf8)!)
        exit(1)
    }
    try! data.write(to: URL(fileURLWithPath: path))
}

let outDir = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
let sizes: [(String, CGFloat)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, px) in sizes {
    writePNG(drawIcon(size: px), to: (outDir as NSString).appendingPathComponent(name))
}
print("ICONSET_DONE \(sizes.count) files")
