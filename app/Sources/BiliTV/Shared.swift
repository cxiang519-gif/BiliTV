//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import SwiftUI
import AppKit
import ImageIO
import MediaPlayer
import BiliKit

/// Local resume memory. The server only tracks play
/// positions when the account's history recording is on;
/// the app keeps its own per-part record on this Mac so
/// resume works regardless (user keeps history off).
enum ResumeStore {
    private static let key = "resumePositionsV1"

    static func get(_ id: String) -> Double {
        (UserDefaults.standard.dictionary(forKey: key)?[id] as? Double) ?? 0
    }

    static func set(_ id: String, _ seconds: Double) {
        var dict = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        dict[id] = seconds
        while dict.count > 400, let anyKey = dict.keys.first { dict.removeValue(forKey: anyKey) }
        UserDefaults.standard.set(dict, forKey: key)
    }

    static func clear(_ id: String) {
        var dict = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        dict.removeValue(forKey: id)
        UserDefaults.standard.set(dict, forKey: key)
        var snaps = UserDefaults.standard.dictionary(forKey: snapKey) ?? [:]
        snaps.removeValue(forKey: id)
        UserDefaults.standard.set(snaps, forKey: snapKey)
    }

    // MARK: snapshots (title/cover for the home shelf)

    private static let snapKey = "resumeSnapshotsV1"

    struct Entry {
        let id: String
        let seconds: Double
        let duration: Double
        let item: VideoItem
        let updated: Date
        var fraction: Double? { duration > 0 ? min(max(seconds / duration, 0), 1) : nil }
    }

    static func setSnapshot(id: String, seconds: Double, duration: Double, item: VideoItem) {
        set(id, seconds)
        var dict = UserDefaults.standard.dictionary(forKey: snapKey) ?? [:]
        dict[id] = ["sec": seconds, "dur": duration, "title": item.title, "cover": item.cover,
                    "owner": item.ownerName, "bvid": item.bvid, "aid": item.aid, "cid": item.cid,
                    "ts": Date().timeIntervalSince1970]
        while dict.count > 24 {
            let oldest = dict.min { (($0.value as? [String: Any])?["ts"] as? Double ?? 0) < (($1.value as? [String: Any])?["ts"] as? Double ?? 0) }?.key
            guard let oldest else { break }
            dict.removeValue(forKey: oldest)
            var positions = UserDefaults.standard.dictionary(forKey: key) ?? [:]
            positions.removeValue(forKey: oldest)
            UserDefaults.standard.set(positions, forKey: key)
        }
        UserDefaults.standard.set(dict, forKey: snapKey)
    }

    static func entries() -> [Entry] {
        let dict = UserDefaults.standard.dictionary(forKey: snapKey) ?? [:]
        return dict.compactMap { (id, raw) -> Entry? in
            guard let m = raw as? [String: Any], let sec = m["sec"] as? Double, sec > 5 else { return nil }
            let dur = m["dur"] as? Double ?? 0
            if dur > 0, sec >= dur - 10 { return nil }
            let item = VideoItem(aid: m["aid"] as? Int ?? 0, bvid: m["bvid"] as? String ?? "",
                                 cid: m["cid"] as? Int ?? 0, title: m["title"] as? String ?? "",
                                 cover: m["cover"] as? String ?? "", duration: Int(dur),
                                 ownerName: m["owner"] as? String ?? "")
            return Entry(id: id, seconds: sec, duration: dur, item: item,
                         updated: Date(timeIntervalSince1970: m["ts"] as? Double ?? 0))
        }.sorted { $0.updated > $1.updated }
    }
}

/// Append one timestamped line to ~/Library/Logs/bilitv.log (the app's black box).
func blog(_ message: String) {
    let line = "[\(Date())] \(message)\n"
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/bilitv.log")
    if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// QR code image for a login URL.
func makeQRImage(_ string: String) -> NSImage? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(string.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
    let rep = NSCIImageRep(ciImage: scaled)
    let image = NSImage(size: rep.size)
    image.addRepresentation(rep)
    return image
}

func formatCount(_ n: Int) -> String {
    if n >= 100_000_000 { return String(format: "%.1f亿", Double(n) / 100_000_000) }
    if n >= 10_000 { return String(format: "%.1f万", Double(n) / 10_000) }
    return "\(n)"
}

func formatDuration(_ seconds: Int) -> String {
    let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
}

func httpsURL(_ raw: String) -> URL? {
    var s = raw
    if s.hasPrefix("//") { s = "https:" + s }
    if s.hasPrefix("http://") { s = "https://" + String(s.dropFirst(7)) }
    return URL(string: s)
}

func coverURL(_ item: VideoItem) -> URL? {
    guard let url = httpsURL(item.cover) else { return nil }
    if item.cover.contains("hdslb.com"), !item.cover.contains("@") {
        return URL(string: item.cover + "@820w_462h_1e_1c.webp") ?? url
    }
    return url
}

/// Big backdrop variant of a cover: Bilibili's CDN serves sized images
/// via an @WxH suffix; falls back to the raw cover when that fails.
func backdropURL(_ raw: String) -> URL? {
    guard let url = httpsURL(raw) else { return nil }
    if raw.contains("hdslb.com"), !raw.contains("@") {
        return URL(string: raw + "@1920w_1080h_1e_1c.webp") ?? url
    }
    return url
}

// MARK: - Image loading (cached)
//
// AsyncImage re-fetched on every appearance, which made every page
// feel like it was loading from scratch. One shared store: memory
// cache in front of a disk-backed URLCache.
final class ImageStore {
    static let shared = ImageStore()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 800
        c.totalCostLimit = 256 * 1024 * 1024
        return c
    }()

    private func cacheKey(_ url: URL, _ maxPixel: Int) -> NSString {
        "\(url.absoluteString)|\(maxPixel)" as NSString
    }

    func peek(_ url: URL) -> NSImage? {
        cache.object(forKey: cacheKey(url, 900)) ?? cache.object(forKey: cacheKey(url, 0))
    }
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 64 * 1024 * 1024,
                                   diskCapacity: 256 * 1024 * 1024)
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    func image(for url: URL, maxPixel: Int = 0) async -> NSImage? {
        let key = cacheKey(url, maxPixel)
        if let hit = cache.object(forKey: key) { return hit }
        if let response = session.configuration.urlCache?.cachedResponse(for: URLRequest(url: url)),
           let img = decode(response.data, maxPixel: maxPixel) {
            cache.setObject(img, forKey: key)
            return img
        }
        do {
            let (data, _) = try await session.data(from: url)
            if let img = decode(data, maxPixel: maxPixel) {
                cache.setObject(img, forKey: key)
                return img
            }
        } catch {}
        return nil
    }

    /// Decode at the size the image will be shown, off
    /// the draw path: NSImage(data:) decodes lazily on
    /// the main thread while drawing, which hitched the
    /// shelves whenever new cards scrolled in (DanmuTV
    /// decodes through CGImageSource the same way).
    private func decode(_ data: Data, maxPixel: Int) -> NSImage? {
        guard maxPixel > 0,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
              ] as CFDictionary) else { return NSImage(data: data) }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    func prefetch(_ urls: [URL]) {
        Task.detached(priority: .utility) {
            for url in urls { _ = await self.image(for: url, maxPixel: 900) }
        }
    }
}

/// AsyncImage's drop-in replacement, backed by ImageStore. Keeps the
/// previous image on screen until the new one arrives (no flash).
struct CachedImage: View {
    let url: URL?
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Color.white.opacity(0.08)
            if let shown = image ?? url.flatMap({ ImageStore.shared.peek($0) }) {
                Image(nsImage: shown).resizable().aspectRatio(contentMode: .fill)
            }
        }
        .task(id: url) {
            guard let url, let loaded = await ImageStore.shared.image(for: url, maxPixel: 900) else { return }
            image = loaded
        }
    }
}

/// Warm the cache for a page of items: covers for all, big backdrops
/// for the first few (the hero's most likely candidates).
func prefetchArtwork(_ items: [VideoItem]) {
    var urls: [URL] = []
    for item in items.prefix(6) {
        if let u = backdropURL(item.cover) { urls.append(u) }
    }
    for item in items {
        if let u = coverURL(item) { urls.append(u) }
    }
    ImageStore.shared.prefetch(urls)
}

// MARK: - Layout constants (tvOS HIG geometry, 1920x1080 canvas)
//
// Safe margins 80, card spacing 40, 4-column card width 410,
// text styles: shelf title 38 (Headline), card title 31 (Callout),
// body 29, captions 25/23, secondary text 60% white, pure black.
enum TV {
    static let pagePadding: CGFloat = 80
    static let cardWidth: CGFloat = 410
    static let cardHeight: CGFloat = 231
    static let cardSpacing: CGFloat = 40
    static let shelfGap: CGFloat = 72
    static let columns = 4
    static let background = Color.black
    static let secondary = Color.white.opacity(0.6)
    static let shelfTitle: CGFloat = 38
    static let cardTitle: CGFloat = 31
    static let body: CGFloat = 29
    static let caption: CGFloat = 25
}

/// Fire-and-forget "add to Watch Later" for detail/hero actions.
func addToWatchLater(_ item: VideoItem) {
    Task {
        try? await API.setWatchLater(aid: item.aid, added: true)
        blog("hero addLater aid=\(item.aid)")
    }
}

/// Fire-and-forget "remove from Watch Later".
func removeFromWatchLater(_ item: VideoItem) {
    Task {
        try? await API.setWatchLater(aid: item.aid, added: false)
        blog("hero removeLater aid=\(item.aid)")
    }
}

// MARK: - Focus treatment
//
// Apple's focus: no border — the card scales up, lifts on a big
// soft shadow, and a light sheen lies over the artwork. Buttons
// invert: translucent fill becomes solid white with black text.

private struct FocusSheen: View {
    let active: Bool
    @State private var sweep: CGFloat = -1.4
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(LinearGradient(colors: [Color.white.opacity(0.30), .clear],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .opacity(active ? 1 : 0)
                if active {
                    Rectangle()
                        .fill(LinearGradient(colors: [.clear, Color.white.opacity(0.20), .clear],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: geo.size.width * 0.45)
                        .offset(x: sweep * geo.size.width)
                        .blendMode(.screen)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .allowsHitTesting(false)
        .onChange(of: active) { _, on in
            if on {
                sweep = -1.4
                withAnimation(.easeInOut(duration: 0.7)) { sweep = 2.4 }
            }
        }
    }
}

/// Ghost shelves shown while a page's first load is in
/// flight — Apple's pages never sit on a spinner over black.
struct SkeletonShelf: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.white.opacity(0.10))
                .frame(width: 180, height: 38)
                .padding(.horizontal, TV.pagePadding)
            HStack(alignment: .top, spacing: TV.cardSpacing) {
                ForEach(0..<4, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 10) {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .frame(width: TV.cardWidth, height: TV.cardHeight)
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                            .frame(width: 300, height: 26)
                    }
                }
            }
            .padding(.horizontal, TV.pagePadding)
        }
        .padding(.vertical, 30)
    }
}

/// The tvOS pill button: translucent at rest, white with black
/// text when it holds focus.
struct TVButton: View {
    let title: String
    var icon: String? = nil
    let focused: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let icon { Image(systemName: icon) }
                Text(title)
            }
            .font(.system(size: TV.body, weight: .medium))
            .foregroundStyle(focused ? Color.black : Color.white)
            .padding(.horizontal, 30)
            .padding(.vertical, 15)
            .background(focused ? Color.white : Color.white.opacity(0.16), in: Capsule())
            .scaleEffect(focused ? 1.10 : 1.0)
            .shadow(color: .black.opacity(focused ? 0.65 : 0), radius: 30, y: 14)
        }
        .buttonStyle(.plain)
        .animation(.spring(response: 0.30, dampingFraction: 0.78), value: focused)
    }
}

// MARK: - Cards

struct VideoCard: View {
    let item: VideoItem
    var focused: Bool = false
    var progress: Double? = nil
    var dimmed: Bool = false
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    CachedImage(url: coverURL(item))
                        .frame(width: TV.cardWidth, height: TV.cardHeight)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    FocusSheen(active: focused)
                    if item.duration > 0 {
                        Text(formatDuration(item.duration))
                            .font(.system(size: 23, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .padding(10)
                    }
                    if let progress {
                        ZStack(alignment: .leading) {
                            Rectangle().fill(Color.white.opacity(0.30))
                            Rectangle().fill(Color.white)
                                .frame(width: TV.cardWidth * CGFloat(min(max(progress, 0), 1)))
                        }
                        .frame(height: 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.white, lineWidth: 3)
                        .opacity(focused ? 0.95 : 0)
                }
                .frame(width: TV.cardWidth, height: TV.cardHeight)
                .scaleEffect(focused ? 1.08 : 1.0)
                .shadow(color: .black.opacity(focused ? 0.7 : 0), radius: 38, y: 18)
                Text(item.title)
                    .font(.system(size: TV.cardTitle, weight: .medium))
                    .foregroundStyle(.white.opacity(focused ? 1.0 : 0.88))
                    .lineLimit(1)
                    .frame(width: TV.cardWidth, alignment: .leading)
                Text("\(item.ownerName) · \(formatCount(item.views))播放")
                    .font(.system(size: TV.caption))
                    .foregroundStyle(TV.secondary)
                    .lineLimit(1)
                    .frame(width: TV.cardWidth, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .opacity(dimmed ? 0.82 : 1.0)
        .animation(.spring(response: 0.30, dampingFraction: 0.78), value: focused)
    }
}

struct LiveCard: View {
    let room: LiveRoom
    var focused: Bool = false
    var dimmed: Bool = false
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 12) {
                ZStack(alignment: .topLeading) {
                    CachedImage(url: httpsURL(room.cover))
                        .frame(width: TV.cardWidth, height: TV.cardHeight)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    FocusSheen(active: focused)
                    Text("直播中")
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.red.opacity(0.92), in: Capsule())
                        .padding(10)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.white, lineWidth: 3)
                        .opacity(focused ? 0.95 : 0)
                }
                .frame(width: TV.cardWidth, height: TV.cardHeight)
                .scaleEffect(focused ? 1.08 : 1.0)
                .shadow(color: .black.opacity(focused ? 0.7 : 0), radius: 38, y: 18)
                Text(room.title)
                    .font(.system(size: TV.cardTitle, weight: .medium))
                    .foregroundStyle(.white.opacity(focused ? 1.0 : 0.88))
                    .lineLimit(1)
                    .frame(width: TV.cardWidth, alignment: .leading)
                Text("\(room.uname) · \(room.area)")
                    .font(.system(size: TV.caption))
                    .foregroundStyle(TV.secondary)
                    .lineLimit(1)
                    .frame(width: TV.cardWidth, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .opacity(dimmed ? 0.82 : 1.0)
        .animation(.spring(response: 0.30, dampingFraction: 0.78), value: focused)
    }
}

struct FolderCardView: View {
    let folder: FavFolder
    var coverRaw: String? = nil
    var focused: Bool = false
    var dimmed: Bool = false
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.07))
                    Image(systemName: "folder.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(.white.opacity(0.18))
                    CachedImage(url: httpsURL(coverRaw ?? folder.cover))
                        .frame(width: TV.cardWidth, height: TV.cardHeight)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    FocusSheen(active: focused)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.white, lineWidth: 3)
                        .opacity(focused ? 0.95 : 0)
                }
                .frame(width: TV.cardWidth, height: TV.cardHeight)
                .scaleEffect(focused ? 1.08 : 1.0)
                .shadow(color: .black.opacity(focused ? 0.7 : 0), radius: 38, y: 18)
                Text(folder.title)
                    .font(.system(size: TV.cardTitle, weight: .medium))
                    .foregroundStyle(.white.opacity(focused ? 1.0 : 0.88))
                    .lineLimit(1)
                    .frame(width: TV.cardWidth, alignment: .leading)
                Text("\(folder.count) 个视频")
                    .font(.system(size: TV.caption))
                    .foregroundStyle(TV.secondary)
                    .lineLimit(1)
                    .frame(width: TV.cardWidth, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .opacity(dimmed ? 0.82 : 1.0)
        .animation(.spring(response: 0.30, dampingFraction: 0.78), value: focused)
    }
}

// MARK: - Shelves (horizontal rows, Apple style)

struct VideoShelf: View {
    let title: String
    let items: [VideoItem]
    let selectedID: String?
    /// True only for the shelf that holds the focus
    /// row; the same video can sit in two shelves and
    /// must light up in just one of them.
    var shelfFocused: Bool = true
    var progress: ((VideoItem) -> Double?)? = nil
    let onSelect: (VideoItem) -> Void
    var onTitle: (() -> Void)? = nil
    @State private var offsetX: CGFloat = 0
    @State private var viewWidth: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button { onTitle?() } label: {
                    Text(title)
                        .font(.system(size: TV.shelfTitle, weight: .medium))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                if onTitle != nil {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(TV.secondary)
                }
            }
            .padding(.horizontal, TV.pagePadding)
            GeometryReader { geo in
                HStack(alignment: .top, spacing: TV.cardSpacing) {
                    ForEach(items) { item in
                        VideoCard(item: item,
                                  focused: shelfFocused && selectedID == item.id,
                                  progress: progress?(item),
                                  dimmed: selectedID != nil && !(shelfFocused && selectedID == item.id)) { onSelect(item) }
                            .id(item.id)
                    }
                }
                .padding(.horizontal, TV.pagePadding)
                .padding(.vertical, 30)
                .geometryGroup()
                .offset(x: -offsetX)
                .animation(.spring(response: 0.45, dampingFraction: 0.88), value: offsetX)
                .onAppear { viewWidth = geo.size.width; retarget() }
                .onChange(of: geo.size.width) { _, w in viewWidth = w; retarget() }
            }
            .frame(height: 392)
            .clipped()
            .onChange(of: selectedID) { _, _ in retarget() }
            .onChange(of: shelfFocused) { _, _ in retarget() }
            .onChange(of: items.count) { _, _ in retarget() }
        }
    }

    private func retarget() {
        guard viewWidth > 0, shelfFocused else { return }
        guard let selectedID, let idx = items.firstIndex(where: { $0.id == selectedID }) else { return }
        let stride = TV.cardWidth + TV.cardSpacing
        let contentW = TV.pagePadding * 2 + CGFloat(items.count) * TV.cardWidth
            + CGFloat(max(0, items.count - 1)) * TV.cardSpacing
        let center = TV.pagePadding + CGFloat(idx) * stride + TV.cardWidth / 2
        offsetX = min(max(center - viewWidth / 2, 0), max(0, contentW - viewWidth))
    }
}

struct LiveShelf: View {
    let title: String
    let rooms: [LiveRoom]
    let selectedID: String?
    let onSelect: (LiveRoom) -> Void
    var onTitle: (() -> Void)? = nil
    @State private var offsetX: CGFloat = 0
    @State private var viewWidth: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button { onTitle?() } label: {
                    Text(title)
                        .font(.system(size: TV.shelfTitle, weight: .medium))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                if onTitle != nil {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(TV.secondary)
                }
            }
            .padding(.horizontal, TV.pagePadding)
            GeometryReader { geo in
                HStack(alignment: .top, spacing: TV.cardSpacing) {
                    ForEach(rooms, id: \.roomID) { room in
                        LiveCard(room: room,
                                 focused: selectedID == "live-\(room.roomID)",
                                 dimmed: selectedID != nil && selectedID != "live-\(room.roomID)") { onSelect(room) }
                            .id("live-\(room.roomID)")
                    }
                }
                .padding(.horizontal, TV.pagePadding)
                .padding(.vertical, 30)
                .geometryGroup()
                .offset(x: -offsetX)
                .animation(.spring(response: 0.45, dampingFraction: 0.88), value: offsetX)
                .onAppear { viewWidth = geo.size.width; retarget() }
                .onChange(of: geo.size.width) { _, w in viewWidth = w; retarget() }
            }
            .frame(height: 392)
            .clipped()
            .onChange(of: selectedID) { _, _ in retarget() }
            .onChange(of: rooms.count) { _, _ in retarget() }
        }
    }

    private func retarget() {
        guard viewWidth > 0 else { return }
        guard let selectedID, let idx = rooms.firstIndex(where: { "live-\($0.roomID)" == selectedID }) else { return }
        let stride = TV.cardWidth + TV.cardSpacing
        let contentW = TV.pagePadding * 2 + CGFloat(rooms.count) * TV.cardWidth
            + CGFloat(max(0, rooms.count - 1)) * TV.cardSpacing
        let center = TV.pagePadding + CGFloat(idx) * stride + TV.cardWidth / 2
        offsetX = min(max(center - viewWidth / 2, 0), max(0, contentW - viewWidth))
    }
}

/// A full grid of cards (a shelf's "see all" page, search results).
struct CardGrid: View {
    let items: [VideoItem]
    let selectedID: String?
    var progress: ((VideoItem) -> Double?)? = nil
    let onSelect: (VideoItem) -> Void

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(TV.cardWidth), spacing: TV.cardSpacing), count: TV.columns),
                  alignment: .leading, spacing: 64) {
            ForEach(items) { item in
                VideoCard(item: item,
                          focused: selectedID == item.id,
                          progress: progress?(item)) { onSelect(item) }
                    .id(item.id)
            }
        }
        .padding(.horizontal, TV.pagePadding)
    }
}

// MARK: - Featured hero (Home's top, paged with left/right)

/// Full-bleed key art with the title set large at the lower left,
/// dissolving into the page at the bottom. Bilibili has no logo
/// art, so the title is set in Title 2 text.
struct FeaturedHero: View {
    let imageRaw: String
    let title: String
    var context: String = ""
    var badge: String? = nil
    let height: CGFloat
    @State private var image: NSImage?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            ZStack {
                Color.black
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        .contentTransition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .clipped()
            .task(id: imageRaw) {
                if let url = backdropURL(imageRaw), let loaded = await ImageStore.shared.image(for: url) {
                    image = loaded
                } else if let url = httpsURL(imageRaw), let loaded = await ImageStore.shared.image(for: url) {
                    image = loaded
                }
            }
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.black.opacity(0.38), .clear],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 120)
                Spacer()
                LinearGradient(colors: [.clear, TV.background],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: height * 0.46)
            }
            .frame(height: height)
            VStack(alignment: .leading, spacing: 14) {
                if let badge {
                    Text(badge)
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.red.opacity(0.92), in: Capsule())
                }
                Text(title)
                    .font(.system(size: 76, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .frame(maxWidth: 1250, alignment: .leading)
                    .shadow(color: .black.opacity(0.5), radius: 12, y: 2)
                if !context.isEmpty {
                    Text(context)
                        .font(.system(size: TV.body))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.5), radius: 8, y: 1)
                }
            }
            .padding(.horizontal, TV.pagePadding)
            .padding(.bottom, 46)
        }
        .frame(height: height)
    }
}

// MARK: - Now Playing (media-key claim)

/// Claims the system media keys while a player is on screen. The
/// phone remote's play/pause arrives as a system media key, and
/// without a Now Playing claim macOS hands it to Apple Music —
/// which is exactly what happened on 2026-12-02 (Music opened
/// instead of the video pausing). Registered remote commands plus
/// a Now Playing info entry make this app the media-key target.
extension Notification.Name {
    /// Posted by the root view when the full player closes,
    /// so an underlying detail preview may resume.
    static let biliPlayerClosed = Notification.Name("BiliTVPlayerClosed")
}

/// Warmed data shared across pages: details prefetched while
/// a card rests under focus, and the play info a detail
/// preview fetched — pressing Play then starts instantly.
/// Play info entries expire after ten minutes; stream URLs
/// do not live much longer than that anyway.
actor WarmCache {
    static let shared = WarmCache()
    private var details: [String: VideoDetail] = [:]
    private var infos: [String: (info: PlayInfo, at: Date)] = [:]

    func detail(for bvid: String) -> VideoDetail? { details[bvid] }
    func store(detail: VideoDetail) { details[detail.item.bvid] = detail }
    func playInfo(bvid: String, cid: Int) -> PlayInfo? {
        guard let entry = infos["\(bvid)|\(cid)"],
              Date().timeIntervalSince(entry.at) < 600 else { return nil }
        return entry.info
    }
    func store(playInfo: PlayInfo, bvid: String, cid: Int) {
        infos["\(bvid)|\(cid)"] = (playInfo, Date())
    }
}

enum DetailPrefetcher {
    static func prefetch(_ item: VideoItem) {
        guard !item.bvid.isEmpty else { return }
        Task.detached {
            if await WarmCache.shared.detail(for: item.bvid) != nil { return }
            if let detail = try? await API.videoDetail(bvid: item.bvid) {
                await WarmCache.shared.store(detail: detail)
                blog("prefetch detail \(item.bvid)")
            }
        }
    }
}

final class NowPlayingClaim {
    static let shared = NowPlayingClaim()
    private var onToggle: (() -> Void)?
    private var registered = false

    func claim(title: String, toggle: @escaping () -> Void) {
        onToggle = toggle
        let center = MPRemoteCommandCenter.shared()
        if !registered {
            registered = true
            center.togglePlayPauseCommand.addTarget { [weak self] _ in
                blog("np cmd toggle")
                self?.fire(self?.onToggle)
                return .success
            }
        }
        center.togglePlayPauseCommand.isEnabled = true
        let info = MPNowPlayingInfoCenter.default()
        info.nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0
        ]
        info.playbackState = .playing
        blog("nowplaying claimed: \(title)")
    }

    /// Keep the system's idea of our state in sync. With only the
    /// toggle command registered and a correct playbackState, one
    /// media-key press is exactly one toggle. (Registering play and
    /// pause commands as well made a single press fire toggle plus
    /// play — the pause stuttered and immediately resumed.)
    func setPlaying(_ playing: Bool) {
        let info = MPNowPlayingInfoCenter.default()
        info.playbackState = playing ? .playing : .paused
        if var dict = info.nowPlayingInfo {
            dict[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
            info.nowPlayingInfo = dict
        }
    }

    func release() {
        onToggle = nil
        let center = MPRemoteCommandCenter.shared()
        center.togglePlayPauseCommand.isEnabled = false
        let info = MPNowPlayingInfoCenter.default()
        info.nowPlayingInfo = nil
        info.playbackState = .stopped
        blog("nowplaying released")
    }

    private func fire(_ action: (() -> Void)?) {
        guard let action else { return }
        Task { @MainActor in action() }
    }
}


/// Keeps the display awake while BiliTV is the active
/// app: a TV app must never let the screen sleep in the
/// middle of browsing or a video. This is the same
/// power assertion video players use; it releases the
/// moment the app resigns active, so normal sleep
/// resumes as soon as the viewer switches away or quits.
final class DisplaySleepGuard {
    static let shared = DisplaySleepGuard()
    private var activity: NSObjectProtocol?

    func setAppActive(_ active: Bool) {
        if active {
            guard activity == nil else { return }
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled],
                reason: "BiliTV is in use")
            blog("display sleep guard on")
        } else {
            guard let activity else { return }
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
            blog("display sleep guard off")
        }
    }
}
