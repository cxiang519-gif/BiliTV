//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import SwiftUI
import AppKit
import AVKit
import BiliKit

/// Video detail, laid out like Apple's: a full-bleed backdrop
/// with a left-column text stack (context line, big title,
/// metadata line, synopsis, pill actions), then shelves —
/// episodes, related, the creator, and an About block at the end.
/// Remote focus walks actions -> episodes -> related.
struct DetailView: View {
    @State private var modalToken = 0
    let item: VideoItem
    let onBack: () -> Void
    let onSelect: (VideoItem) -> Void
    let onPlay: (PlayRequest) -> Void

    @EnvironmentObject private var account: AccountStore
    @State private var detail: VideoDetail?
    private static var detailCache: [String: VideoDetail] = [:]
    @State private var related: [VideoItem] = []
    @State private var folders: [FavFolder] = []
    @State private var inWatchLater = false
    @State private var showFavPicker = false
    @State private var favRow = 0
    @State private var actionNote = ""
    @State private var backdropImage: NSImage?
    @StateObject private var preview = BackdropPreviewModel()
    @State private var focusRow = 0
    @State private var focusCol = 0
    @State private var scrollTarget: String?

    private var partsCount: Int { (detail?.pages.count ?? 0) > 1 ? detail?.pages.count ?? 0 : 0 }
    private var rowCounts: [Int] {
        var counts = [3]
        if partsCount > 0 { counts.append(partsCount) }
        if !related.isEmpty { counts.append(related.count) }
        return counts
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                backdrop
                    .id("d-top")
                VStack(alignment: .leading, spacing: 46) {
                    if let detail, !detail.desc.isEmpty {
                        Text(detail.desc)
                            .font(.system(size: TV.body))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(3)
                            .frame(maxWidth: 1150, alignment: .leading)
                            .padding(.horizontal, TV.pagePadding)
                    }
                    actionRow
                        .padding(.horizontal, TV.pagePadding)
                    if partsCount > 0, let detail {
                        partsShelf(detail)
                            .id("d-parts")
                    }
                    if !related.isEmpty {
                        VideoShelf(title: "相关推荐", items: related,
                                   selectedID: focusRow == rowCounts.count - 1 && !related.isEmpty ? related[min(focusCol, related.count - 1)].id : nil,
                                   onSelect: onSelect)
                            .id("d-related")
                    }
                    creatorRow
                        .padding(.horizontal, TV.pagePadding)
                    aboutBlock
                        .padding(.horizontal, TV.pagePadding)
                }
                .padding(.top, 36)
                .padding(.bottom, 60)
            }
        }
        .ignoresSafeArea(edges: .top)
        .scrollPosition(id: $scrollTarget)
        .background(TV.background.ignoresSafeArea())
        .task(id: item.id) { await load() }
        .onAppear { registerKeys() }
        .onDisappear { preview.stop(); FocusEngine.shared.releaseModal(modalToken) }
        .onReceive(NotificationCenter.default.publisher(for: .biliPlayerClosed)) { _ in preview.resume() }
        .overlay { if showFavPicker { favPicker } }
    }

    // MARK: pieces

    private var backdrop: some View {
        ZStack(alignment: .bottomLeading) {
            ZStack {
                Color.black
                if let backdropImage {
                    Image(nsImage: backdropImage).resizable().aspectRatio(contentMode: .fill)
                }
                if let previewPlayer = preview.player {
                    PreviewPlayerView(player: previewPlayer)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 540)
            .clipped()
            .task(id: item.id) {
                if let url = backdropURL(item.cover), let loaded = await ImageStore.shared.image(for: url) {
                    backdropImage = loaded
                } else if let url = coverURL(item), let loaded = await ImageStore.shared.image(for: url) {
                    backdropImage = loaded
                }
            }
            LinearGradient(colors: [.clear, TV.background],
                           startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 14) {
                Text(contextLine)
                    .font(.system(size: TV.body))
                    .foregroundStyle(.white.opacity(0.78))
                    .shadow(color: .black.opacity(0.5), radius: 8, y: 1)
                Text(item.title)
                    .font(.system(size: 76, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .frame(maxWidth: 1250, alignment: .leading)
                    .shadow(color: .black.opacity(0.5), radius: 12, y: 2)
                Text(metadataLine)
                    .font(.system(size: TV.caption))
                    .foregroundStyle(.white.opacity(0.72))
                    .shadow(color: .black.opacity(0.5), radius: 8, y: 1)
            }
            .padding(.horizontal, TV.pagePadding)
            .padding(.bottom, 34)
        }
        .frame(height: 540)
    }

    private var contextLine: String {
        var parts: [String] = []
        if let detail, !detail.tname.isEmpty { parts.append(detail.tname) }
        parts.append(item.ownerName)
        return parts.joined(separator: " · ")
    }

    private var metadataLine: String {
        var parts: [String] = []
        if item.pubdate > 0 {
            let year = Calendar.current.component(.year, from: Date(timeIntervalSince1970: TimeInterval(item.pubdate)))
            parts.append("\(year)")
        }
        if item.duration > 0 { parts.append(formatDuration(item.duration)) }
        parts.append("\(formatCount(item.views))播放")
        parts.append("\(formatCount(item.danmaku))弹幕")
        if let detail {
            parts.append("\(formatCount(detail.likes))点赞")
            parts.append("\(formatCount(detail.favorites))收藏")
        }
        return parts.joined(separator: " · ")
    }

    private var actionRow: some View {
        HStack(spacing: 16) {
            TVButton(title: "播放", icon: "play.fill", focused: focusRow == 0 && focusCol == 0) {
                focusRow = 0; focusCol = 0
                playFromPart(0)
            }
            TVButton(title: inWatchLater ? "已加入稍后再看" : "稍后再看",
                     icon: inWatchLater ? "checkmark" : "plus",
                     focused: focusRow == 0 && focusCol == 1) {
                focusRow = 0; focusCol = 1
                Task { await toggleWatchLater() }
            }
            TVButton(title: "收藏", icon: "star", focused: focusRow == 0 && focusCol == 2) {
                focusRow = 0; focusCol = 2
                Task { await openFavPicker() }
            }
            if !actionNote.isEmpty {
                Text(actionNote)
                    .font(.system(size: TV.caption))
                    .foregroundStyle(TV.secondary)
            }
            Spacer()
        }
    }

    private func partsShelf(_ detail: VideoDetail) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("选集")
                .font(.system(size: TV.shelfTitle, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, TV.pagePadding)
            GeometryReader { geo in
                HStack(alignment: .top, spacing: TV.cardSpacing) {
                    ForEach(Array(detail.pages.enumerated()), id: \.element.cid) { index, page in
                        episodeCard(detail, index: index, page: page)
                    }
                }
                .padding(.horizontal, TV.pagePadding)
                .padding(.vertical, 30)
                .geometryGroup()
                .offset(x: -partsOffsetX(width: geo.size.width, count: detail.pages.count))
                .animation(.spring(response: 0.45, dampingFraction: 0.88), value: focusCol)
            }
            .frame(height: 392)
            .clipped()
        }
    }

    private func episodeCard(_ detail: VideoDetail, index: Int, page: VideoPage) -> some View {
        let focused = focusRow == 1 && focusCol == index && partsCount > 0
        return Button {
            focusRow = 1; focusCol = index
            playFromPart(index)
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                ZStack(alignment: .bottomLeading) {
                    CachedImage(url: coverURL(item))
                        .frame(width: TV.cardWidth, height: TV.cardHeight)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    Text("P\(page.page)")
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .padding(10)
                }
                .frame(width: TV.cardWidth, height: TV.cardHeight)
                .scaleEffect(focused ? 1.08 : 1.0)
                .shadow(color: .black.opacity(focused ? 0.55 : 0), radius: 26, y: 12)
                Text(page.part)
                    .font(.system(size: TV.cardTitle, weight: .medium))
                    .foregroundStyle(.white.opacity(focused ? 1.0 : 0.88))
                    .lineLimit(1)
                    .frame(width: TV.cardWidth, alignment: .leading)
                Text(formatDuration(page.duration))
                    .font(.system(size: TV.caption))
                    .foregroundStyle(TV.secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.16), value: focused)
    }

    private var creatorRow: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("主创")
                .font(.system(size: TV.shelfTitle, weight: .medium))
                .foregroundStyle(.white)
            HStack(spacing: 18) {
                CachedImage(url: httpsURL(item.ownerFace))
                    .frame(width: 110, height: 110)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.ownerName)
                        .font(.system(size: TV.cardTitle, weight: .medium))
                        .foregroundStyle(.white)
                    Text("UP主")
                        .font(.system(size: TV.caption))
                        .foregroundStyle(TV.secondary)
                }
            }
        }
    }

    private var aboutBlock: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("关于")
                .font(.system(size: TV.shelfTitle, weight: .medium))
                .foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 10) {
                aboutRow("UP主", item.ownerName)
                if let detail, !detail.tname.isEmpty { aboutRow("分区", detail.tname) }
                if item.pubdate > 0 {
                    aboutRow("发布时间", Self.dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(item.pubdate))))
                }
                aboutRow("BV号", item.bvid)
                aboutRow("播放", "\(formatCount(item.views))")
                aboutRow("弹幕", "\(formatCount(item.danmaku))")
                if let detail {
                    aboutRow("点赞", "\(formatCount(detail.likes))")
                    aboutRow("投币", "\(formatCount(detail.coins))")
                    aboutRow("收藏", "\(formatCount(detail.favorites))")
                    aboutRow("分享", "\(formatCount(detail.shares))")
                }
            }
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private func aboutRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 24) {
            Text(label)
                .font(.system(size: TV.caption))
                .foregroundStyle(TV.secondary)
                .frame(width: 130, alignment: .leading)
            Text(value)
                .font(.system(size: TV.caption))
                .foregroundStyle(.white.opacity(0.9))
            Spacer()
        }
    }

    private var favPicker: some View {
        HStack {
            Spacer()
            VStack(alignment: .leading, spacing: 18) {
                Text("收藏到")
                    .font(.system(size: TV.shelfTitle, weight: .semibold))
                    .foregroundStyle(.white)
                if folders.isEmpty {
                    Text("正在加载收藏夹…")
                        .font(.system(size: TV.body))
                        .foregroundStyle(TV.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(folders.indices, id: \.self) { index in
                            favFolderRow(index)
                        }
                        favDoneRow
                    }
                }
            }
            .padding(24)
            .frame(width: 480, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color.black.opacity(0.30))
                    )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.trailing, 44)
        .background(Color.black.opacity(0.25))
    }

    private func favFolderRow(_ index: Int) -> some View {
        let folder = folders[index]
        let focused = favRow == index
        return Button {
            favRow = index
            Task { await toggleFavorite(folder) }
        } label: {
            HStack(spacing: 14) {
                Text(folder.title)
                    .font(.system(size: TV.body, weight: focused ? .semibold : .regular))
                    .lineLimit(1)
                Spacer()
                Text("\(folder.count)")
                    .font(.system(size: TV.caption))
                    .foregroundStyle(focused ? Color.black.opacity(0.55) : TV.secondary)
                if folder.containsVideo {
                    Image(systemName: "checkmark")
                        .font(.system(size: 22, weight: .semibold))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(focused ? Color.white : Color.white.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(focused ? .black : .white)
        }
        .buttonStyle(.plain)
    }

    private var favDoneRow: some View {
        let focused = favRow == folders.count
        return Button { showFavPicker = false } label: {
            HStack {
                Text("完成")
                    .font(.system(size: TV.body, weight: .medium))
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(focused ? Color.white : Color.white.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(focused ? .black : .white)
        }
        .buttonStyle(.plain)
    }

    // MARK: remote focus

    private func registerKeys() {
        modalToken = FocusEngine.shared.claimModal { code in
            if showFavPicker {
                switch code {
                case 126: favRow = max(favRow - 1, 0)
                case 125: favRow = min(favRow + 1, folders.count)
                case 36, 49:
                    if favRow < folders.count {
                        Task { await toggleFavorite(folders[favRow]) }
                    } else {
                        showFavPicker = false
                    }
                case 53: showFavPicker = false
                default: break
                }
                return true
            }
            switch code {
            case 64: Task { await openFavPicker() }; return true
            case 53: onBack(); return true
            case 123: moveFocus(-1, 0); return true
            case 124: moveFocus(1, 0); return true
            case 125: moveFocus(0, 1); return true
            case 126: moveFocus(0, -1); return true
            case 36, 49: activateFocus(); return true
            default: return false
            }
        }
    }

    private func moveFocus(_ dx: Int, _ dy: Int) {
        let counts = rowCounts
        guard !counts.isEmpty else { return }
        if dy != 0 {
            focusRow = min(max(focusRow + dy, 0), counts.count - 1)
            focusCol = min(focusCol, counts[focusRow] - 1)
        }
        if dx != 0 {
            focusCol = min(max(focusCol + dx, 0), counts[focusRow] - 1)
        }
        blog("detail focus row=\(focusRow) col=\(focusCol)")
        switch focusRow {
        case 0: scrollTarget = "d-top"
        case 1 where partsCount > 0: scrollTarget = "d-parts"
        default:
            if !related.isEmpty {
                scrollTarget = "d-related"
            }
        }
    }

    private func activateFocus() {
        let counts = rowCounts
        guard counts.indices.contains(focusRow) else { return }
        if focusRow == 0 {
            switch focusCol {
            case 0: playFromPart(0)
            case 1: Task { await toggleWatchLater() }
            default: Task { await openFavPicker() }
            }
        } else if focusRow == 1 && partsCount > 0 {
            playFromPart(focusCol)
        } else if !related.isEmpty {
            onSelect(related[min(focusCol, related.count - 1)])
        }
    }

    private func playFromPart(_ index: Int) {
        guard let detail else { return }
        preview.pause()
        onPlay(PlayRequest(item: item, pages: detail.pages, pageIndex: index))
    }

    private func partsOffsetX(width: CGFloat, count: Int) -> CGFloat {
        let step = TV.cardWidth + TV.cardSpacing
        let viewport = max(width - TV.pagePadding * 2, 1)
        let content = CGFloat(count) * TV.cardWidth + CGFloat(max(count - 1, 0)) * TV.cardSpacing
        let centered = CGFloat(focusCol) * step - (viewport - TV.cardWidth) / 2
        return min(max(centered, 0), max(content - viewport, 0))
    }

    // MARK: data

    private func load() async {
        detail = Self.detailCache[item.bvid]
        related = []
        focusRow = 0
        focusCol = 0
        // Related and watch-later fire in parallel with
        // the detail request (DanmuTV does the same);
        // serializing them made recommendations arrive
        // seconds after the page opened.
        async let relatedTask = API.related(bvid: item.bvid)
        async let watchTask = API.isInWatchLater(aid: item.aid)
        do {
            let fresh = try await API.videoDetail(bvid: item.bvid)
            detail = fresh
            Self.detailCache[item.bvid] = fresh
            await WarmCache.shared.store(detail: fresh)
            blog("detail loaded \(item.bvid) pages=\(fresh.pages.count)")
        } catch {
            blog("detail failed: \(error)")
        }
        related = (try? await relatedTask) ?? []
        inWatchLater = (try? await watchTask) ?? false
        if detail == nil { detail = await WarmCache.shared.detail(for: item.bvid) }
        if let detail, let first = detail.pages.first {
            preview.start(item: item, page: first)
        }
    }

    private func openFavPicker() async {
        folders = (try? await API.favFolders(mid: account.mid, aid: item.aid)) ?? []
        favRow = folders.firstIndex(where: { $0.containsVideo }) ?? 0
        showFavPicker = true
    }

    private func toggleFavorite(_ folder: FavFolder) async {
        do {
            if folder.containsVideo {
                try await API.setFavorite(aid: item.aid, add: [], remove: [folder.id])
            } else {
                try await API.setFavorite(aid: item.aid, add: [folder.id], remove: [])
            }
            folders = (try? await API.favFolders(mid: account.mid, aid: item.aid)) ?? folders
            actionNote = folder.containsVideo ? "已取消收藏" : "已收藏到「\(folder.title)」"
            blog("favorite toggled \(item.bvid) folder=\(folder.id) was=\(folder.containsVideo)")
        } catch {
            actionNote = "收藏失败"
            blog("favorite failed: \(error)")
        }
    }

    private func toggleWatchLater() async {
        do {
            try await API.setWatchLater(aid: item.aid, added: !inWatchLater)
            inWatchLater.toggle()
            actionNote = inWatchLater ? "已加入稍后再看" : "已移出稍后再看"
            blog("watchLater toggled \(item.bvid) now=\(inWatchLater)")
        } catch {
            actionNote = "操作失败"
            blog("watchLater failed: \(error)")
        }
    }
}


/// Muted, looping preview in the detail backdrop — the
/// Apple TV detail page plays the feature behind its text.
/// Built exactly like the real player (same DASH loader),
/// capped at 1080p, and its play info is left in the warm
/// cache so pressing Play starts without a fetch.
@MainActor
final class BackdropPreviewModel: ObservableObject {
    @Published var player: AVPlayer?
    private var loader: DashResourceLoader?
    private var endObserver: NSObjectProtocol?
    private var generation = 0

    func start(item: VideoItem, page: VideoPage) {
        generation += 1
        let gen = generation
        teardown()
        Task { [weak self] in
            guard let self else { return }
            do {
                let info = try await API.playInfo(bvid: item.bvid, cid: page.cid)
                guard gen == self.generation else { return }
                await WarmCache.shared.store(playInfo: info, bvid: item.bvid, cid: page.cid)
                let preferences = StreamPreferences(preferredCodec: 12, supportedCodecs: [7, 12], manualQuality: 80)
                let headers = ["AVURLAssetHTTPHeaderFieldsKey": BiliClient.mediaHeaders]
                let playerItem: AVPlayerItem
                if info.hasDash, let selection = StreamSelector.select(info, preferences) {
                    let newLoader = DashResourceLoader(selection: selection, policy: CDNPolicy(), fastLoad: true)
                    let asset = AVURLAsset(url: DashResourceLoader.masterURL, options: headers)
                    asset.resourceLoader.setDelegate(newLoader, queue: newLoader.queue)
                    await newLoader.session.prepare()
                    guard gen == self.generation else { return }
                    self.loader = newLoader
                    playerItem = AVPlayerItem(asset: asset)
                } else {
                    let stream = try await API.progressiveStream(bvid: item.bvid, cid: page.cid)
                    guard gen == self.generation else { return }
                    playerItem = AVPlayerItem(asset: AVURLAsset(url: stream.url, options: headers))
                }
                let p = AVPlayer(playerItem: playerItem)
                p.isMuted = true
                p.actionAtItemEnd = .none
                self.endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime, object: playerItem, queue: .main) { _ in
                    p.seek(to: .zero) { _ in p.play() }
                }
                self.player = p
                p.play()
                blog("preview playing \(item.bvid)")
            } catch {
                blog("preview failed: \(error)")
            }
        }
    }

    func pause() { player?.pause() }
    func resume() { player?.play() }
    func stop() { generation += 1; teardown() }

    private func teardown() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        loader = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}

struct PreviewPlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .none
        v.videoGravity = .resizeAspectFill
        v.player = player
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }
}
