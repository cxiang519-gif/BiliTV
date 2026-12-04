//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import SwiftUI
import AppKit
import AVFoundation
import CoreText
import BiliKit

/// Danmaku overlay, layer-based (ported from DanmuTV's renderer
/// design, 2026-12-02). The previous SwiftUI version recomputed
/// view layout ten times a second, which capped the motion at
/// 10 fps — visibly choppy. Here each comment is rasterized once
/// into an image on a CALayer, lane assignment comes from
/// BiliKit's DanmakuLayout, and a display link moves the layers
/// every frame. SwiftUI only hosts the view; it does no per-frame
/// work.
struct DanmakuView: View {
    let items: [Danmaku]
    let player: AVPlayer
    var fontScale: Double = 1
    var opacity: Double = 1
    var areaFraction: Double = 1

    var body: some View {
        DanmakuHost(items: items, player: player, fontScale: fontScale,
                    opacity: opacity, areaFraction: areaFraction)
    }
}

private struct DanmakuHost: NSViewRepresentable {
    let items: [Danmaku]
    let player: AVPlayer
    let fontScale: Double
    let opacity: Double
    let areaFraction: Double

    func makeNSView(context: Context) -> DanmakuNSView {
        let view = DanmakuNSView()
        view.configure(items: items, player: player, fontScale: fontScale,
                       opacity: opacity, areaFraction: areaFraction)
        return view
    }

    func updateNSView(_ view: DanmakuNSView, context: Context) {
        view.configure(items: items, player: player, fontScale: fontScale,
                       opacity: opacity, areaFraction: areaFraction)
    }
}

final class DanmakuNSView: NSView {
    private let container = CALayer()
    private var pool: [CALayer] = []

    private struct Active {
        var layer: CALayer
        var start: Double
        var width: Double
        var lane: Int
        var mode: Danmaku.Mode
    }

    private var active: [Active] = []
    private var laneLayout: DanmakuLayout?
    private var items: [Danmaku] = []
    private var itemsKey = ""
    private var cursor = 0
    private var lastNow: Double = -1
    private weak var player: AVPlayer?
    private var fontScale: Double = 1
    private var dmOpacity: Double = 1
    private var dmArea: Double = 1
    private var layoutHeight: CGFloat = -1
    private var link: CADisplayLink?
    private let rasterCache = NSCache<NSString, CGImage>()

    private static let fixedDuration = 4.5
    private static let scrollDuration = 9.0
    private static let maxSpawnsPerTick = 12

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(container)
        container.opacity = 0.92
        rasterCache.countLimit = 600
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        container.frame = bounds
        if laneLayout == nil || laneLayout!.width != Double(bounds.width) || layoutHeight != bounds.height {
            resetLayout()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            link?.invalidate()
            link = nil
        } else {
            startLink()
        }
    }

    func configure(items newItems: [Danmaku], player: AVPlayer, fontScale: Double,
                   opacity: Double = 1, areaFraction: Double = 1) {
        self.player = player
        if self.fontScale != fontScale {
            self.fontScale = fontScale
            clear()
            resetLayout()
        }
        if dmOpacity != opacity {
            dmOpacity = opacity
            container.opacity = Float(0.92 * opacity)
        }
        if dmArea != areaFraction {
            dmArea = areaFraction
            clear()
        }
        let key = "\(newItems.count)|\(newItems.first?.id ?? -1)|\(newItems.last?.id ?? -1)"
        if key != itemsKey {
            itemsKey = key
            items = newItems
            clear()
            cursor = 0
            lastNow = -1
        }
        startLink()
    }

    private func startLink() {
        guard link == nil, window != nil else { return }
        let displayLink = displayLink(target: self, selector: #selector(tick))
        displayLink.add(to: .main, forMode: .common)
        link = displayLink
    }

    private func resetLayout() {
        guard bounds.width > 0 else { laneLayout = nil; return }
        layoutHeight = bounds.height
        let laneHeight = 40 * fontScale * 1.32
        let lanes = max(1, min(20, Int(Double(bounds.height) * dmArea / laneHeight)))
        laneLayout = DanmakuLayout(width: Double(bounds.width), lanes: lanes,
                               scrollDuration: Self.scrollDuration,
                               fixedDuration: Self.fixedDuration, gap: 24)
    }

    private func clear() {
        for item in active { recycle(item.layer) }
        active = []
        resetLayout()
    }

    /// Live mode: append newly arrived items without clearing
    /// what's on screen. Items carry times on the live player's
    /// clock, a hair ahead of the current position.
    func appendItems(_ more: [Danmaku]) {
        guard !more.isEmpty else { return }
        items.append(contentsOf: more)
        startLink()
    }

    private func recycle(_ layer: CALayer) {
        layer.isHidden = true
        layer.contents = nil
        if pool.count < 200 { pool.append(layer) } else { layer.removeFromSuperlayer() }
    }

    @objc private func tick() {
        guard let player, bounds.width > 0 else { return }
        let now = player.currentTime().seconds
        guard now.isFinite else { return }
        if laneLayout == nil { resetLayout() }
        if lastNow >= 0, abs(now - lastNow) > 1.5 {
            // Seek (or a new stream): drop what's on screen and
            // resync the spawn cursor to the new position.
            clear()
            cursor = items.firstIndex(where: { $0.time > now - 0.05 }) ?? items.count
        }
        lastNow = now
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spawnDue(now)
        step(now)
        CATransaction.commit()
    }

    private func spawnDue(_ now: Double) {
        var spawned = 0
        while cursor < items.count, items[cursor].time <= now {
            let d = items[cursor]
            cursor += 1
            guard d.time >= now - 1.0, spawned < Self.maxSpawnsPerTick else { continue }
            show(d, at: d.time)
            spawned += 1
        }
    }

    private func show(_ d: Danmaku, at start: Double) {
        guard var laneLayout, let bitmap = rasterize(d) else { return }
        guard let placement = laneLayout.place(d.mode, textWidth: Double(bitmap.size.width), now: start) else {
            self.laneLayout = laneLayout
            return
        }
        self.laneLayout = laneLayout
        let layer = pool.popLast() ?? CALayer()
        layer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull()]
        layer.contents = bitmap.image
        layer.contentsScale = bitmap.scale
        layer.bounds = CGRect(origin: .zero, size: bitmap.size)
        layer.position = CGPoint(x: -10000, y: 0)
        layer.isHidden = false
        if layer.superlayer == nil { container.addSublayer(layer) }
        active.append(Active(layer: layer, start: start, width: Double(bitmap.size.width),
                             lane: placement.lane, mode: d.mode))
    }

    private func step(_ now: Double) {
        guard let laneLayout, !active.isEmpty else { return }
        let laneHeight = 40 * fontScale * 1.32
        let height = Double(bounds.height)
        var keep: [Active] = []
        keep.reserveCapacity(active.count)
        for item in active {
            switch item.mode {
            case .scroll:
                let x = laneLayout.x(start: item.start, textWidth: item.width, now: now)
                if x + item.width < 0 || now < item.start {
                    recycle(item.layer)
                    continue
                }
                item.layer.position = CGPoint(x: x + item.width / 2,
                                              y: height - laneHeight * (Double(item.lane) + 0.5))
            case .top, .bottom:
                if now - item.start > Self.fixedDuration || now < item.start {
                    recycle(item.layer)
                    continue
                }
                let y = item.mode == .top
                    ? height - laneHeight * (Double(item.lane) + 0.5)
                    : laneHeight * (Double(item.lane) + 0.5)
                item.layer.position = CGPoint(x: Double(bounds.midX), y: y)
            }
            keep.append(item)
        }
        active = keep
    }

    /// Rasterize one comment to a bitmap once; layers then move
    /// for free. Cached by text/color/size. Recipe ported from
    /// DanmuTV's DanmakuRasterizer (2026-12-02): a semibold CTLine
    /// with the outline drawn as the same line in the outline
    /// color at eight offsets around the fill — no path stroking,
    /// which is what made the NSAttributedString stroke version
    /// look hollow on screen. Drawn in the context's native y-up
    /// space (offscreen probe, 2026-12-02: the plain y-up draw
    /// is the upright one). Dark comments get a light outline.
    private func rasterize(_ d: Danmaku) -> (image: CGImage, size: CGSize, scale: CGFloat)? {
        let fontSize = 40 * CGFloat(fontScale) * CGFloat(min(max(d.fontSize, 12), 64)) / 25
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let key = "\(d.text)|\(d.color)|\(fontSize)|\(scale)" as NSString
        if let hit = rasterCache.object(forKey: key) {
            return (hit, CGSize(width: CGFloat(hit.width) / scale, height: CGFloat(hit.height) / scale), scale)
        }
        let r = Double((d.color >> 16) & 0xFF)
        let g = Double((d.color >> 8) & 0xFF)
        let b = Double(d.color & 0xFF)
        let fill = NSColor(red: CGFloat(r / 255), green: CGFloat(g / 255), blue: CGFloat(b / 255), alpha: 1)
        let outline: NSColor = (0.299 * r + 0.587 * g + 0.114 * b < 80) ? .white : .black
        let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        func makeLine(_ color: NSColor) -> CTLine {
            let attributed = NSAttributedString(string: d.text, attributes: [
                .font: font, .foregroundColor: color
            ])
            return CTLineCreateWithAttributedString(attributed)
        }
        let fillLine = makeLine(fill)
        let outlineLine = makeLine(outline)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(fillLine, &ascent, &descent, nil))
        let pad = max(2, (fontSize * 0.06).rounded())
        let size = CGSize(width: ceil(textWidth + pad * 2), height: ceil(ascent + descent + pad * 2))
        guard size.width > 0, size.height > 0,
              let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.setShouldSubpixelQuantizeFonts(false)
        let origin = CGPoint(x: pad, y: pad + descent)
        let radius = pad * 0.75
        for i in 0..<8 {
            let angle = CGFloat(i) * .pi / 4
            context.textPosition = CGPoint(x: origin.x + radius * cos(angle),
                                           y: origin.y + radius * sin(angle))
            CTLineDraw(outlineLine, context)
        }
        context.textPosition = origin
        CTLineDraw(fillLine, context)
        guard let image = context.makeImage() else { return nil }
        rasterCache.setObject(image, forKey: key)
        return (image, size, scale)
    }
}


/// Live danmaku overlay: same renderer, append-only delivery.
struct LiveDanmakuView: View {
    let items: [Danmaku]
    let player: AVPlayer
    var opacity: Double = 1
    var areaFraction: Double = 1

    var body: some View {
        LiveDanmakuHost(items: items, player: player, opacity: opacity, areaFraction: areaFraction)
    }
}

private struct LiveDanmakuHost: NSViewRepresentable {
    let items: [Danmaku]
    let player: AVPlayer
    let opacity: Double
    let areaFraction: Double

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> DanmakuNSView {
        let view = DanmakuNSView()
        context.coordinator.delivered = items.count
        context.coordinator.epoch = items.first?.id ?? 0
        context.coordinator.opacity = opacity
        context.coordinator.area = areaFraction
        view.configure(items: items, player: player, fontScale: 1,
                       opacity: opacity, areaFraction: areaFraction)
        return view
    }

    func updateNSView(_ view: DanmakuNSView, context: Context) {
        if context.coordinator.opacity != opacity || context.coordinator.area != areaFraction {
            context.coordinator.opacity = opacity
            context.coordinator.area = areaFraction
            view.configure(items: items, player: player, fontScale: 1,
                           opacity: opacity, areaFraction: areaFraction)
        }
        let epoch = items.first?.id ?? 0
        if epoch != context.coordinator.epoch {
            context.coordinator.epoch = epoch
            context.coordinator.delivered = items.count
            view.configure(items: items, player: player, fontScale: 1,
                           opacity: opacity, areaFraction: areaFraction)
        } else if items.count > context.coordinator.delivered {
            view.appendItems(Array(items[context.coordinator.delivered...]))
            context.coordinator.delivered = items.count
        }
    }

    final class Coordinator {
        var delivered = 0
        var epoch: Int64 = 0
        var opacity: Double = -1
        var area: Double = -1
    }
}
