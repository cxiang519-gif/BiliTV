//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import SwiftUI
import BiliKit

// Pages are built the Apple way now: a featured hero where one
// belongs, then horizontal shelves with 38pt titles — no walls.
// The focus engine walks shelf rows; each shelf scrolls itself to
// the selection, and the page scrolls vertically the same way.

// MARK: - 主页（热门）

struct HomeView: View {
    let isActive: Bool
    let onSelect: (VideoItem) -> Void
    let onSeeAll: (String, [VideoItem]) -> Void
    @ObservedObject private var engine = FocusEngine.shared
    @State private var items: [VideoItem] = []
    @State private var ranking: [VideoItem] = []
    @State private var page = 0
    @State private var noMore = false
    @State private var loading = false
    @State private var scrollTarget: String?
    @State private var settledID: String?
    @State private var settleTask: Task<Void, Never>?
    @State private var resumeItems: [VideoItem] = []
    @State private var resumeProgress: [String: Double] = [:]

    private var featured: [VideoItem] { Array(items.prefix(10)) }
    /// The same video can sit in both shelves; showing it twice
    /// makes both shelves answer one selection (and scroll
    /// together). Apple dedupes across rows — so do we.
    private var rankingVisible: [VideoItem] {
        let pop = Set(items.map(\.id))
        return ranking.filter { !pop.contains($0.id) }
    }
    private var heroItem: VideoItem? {
        // Backdrop follows the focus — but only once the
        // focus settles. Swapping a full-screen image on
        // every step of a swipe churned the compositor;
        // Apple TV updates its backdrop on dwell too.
        if let id = settledID ?? engine.selectedID,
           let hit = resumeItems.first(where: { $0.id == id })
               ?? items.first(where: { $0.id == id })
               ?? rankingVisible.first(where: { $0.id == id }) {
            return hit
        }
        return featured.first
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: TV.shelfGap) {
                    if let heroItem {
                        FeaturedHero(imageRaw: heroItem.cover,
                                     title: heroItem.title,
                                     context: "\(heroItem.ownerName) · \(formatCount(heroItem.views))播放",
                                     height: geo.size.height * 0.54)
                            .id("home-top")
                    }
                    if !resumeItems.isEmpty {
                        VideoShelf(title: "继续观看", items: resumeItems, selectedID: engine.selectedID,
                                   shelfFocused: engine.focusRow == 0,
                                   progress: { resumeProgress[$0.id] },
                                   onSelect: onSelect,
                                   onTitle: { onSeeAll("继续观看", resumeItems) })
                        .id("shelf-resume")
                    }
                    if items.isEmpty {
                        SkeletonShelf()
                        SkeletonShelf()
                    } else {
                        VideoShelf(title: "热门推荐", items: items, selectedID: engine.selectedID,
                                   shelfFocused: engine.focusRow == (resumeItems.isEmpty ? 0 : 1),
                                   onSelect: onSelect,
                                   onTitle: { onSeeAll("热门推荐", items) })
                        .id("shelf-popular")
                    }
                    if !ranking.isEmpty {
                        VideoShelf(title: "排行榜", items: rankingVisible, selectedID: engine.selectedID,
                                   shelfFocused: engine.focusRow == (resumeItems.isEmpty ? 1 : 2),
                                   onSelect: onSelect,
                                   onTitle: { onSeeAll("排行榜", ranking) })
                        .id("shelf-ranking")
                    }
                    Spacer(minLength: 30)
                }
            }
            .scrollPosition(id: $scrollTarget)
        .animation(.spring(response: 0.45, dampingFraction: 0.88), value: scrollTarget)
            .onChange(of: engine.selectedID) { _, id in
                guard isActive else { return }
                scrollTarget = homeScrollTarget(forRow: engine.focusRow)
                if let id, let idx = items.firstIndex(where: { $0.id == id }), idx >= items.count - 8 {
                    Task { await loadMore() }
                }
            }
            .onChange(of: engine.focusRow) { _, _ in
                guard isActive else { return }
                scrollTarget = homeScrollTarget(forRow: engine.focusRow)
            }
        }
        .task {
            refreshResume()
            if items.isEmpty { Task { await loadMore() } }
            if ranking.isEmpty { await loadRanking() }
            syncEngine()
        }
        .onChange(of: items.count) { _, _ in syncEngine() }
        .onChange(of: ranking.count) { _, _ in syncEngine() }
        .onChange(of: resumeItems.count) { _, _ in syncEngine() }
        .onChange(of: isActive) { _, active in if active { refreshResume(); syncEngine() } }
        .onChange(of: engine.selectedID) { _, id in
            settleTask?.cancel()
            settleTask = Task {
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled else { return }
                settledID = id
                if let id, let hit = (resumeItems + items + ranking).first(where: { $0.id == id }) {
                    DetailPrefetcher.prefetch(hit)
                }
            }
        }
    }

    private func refreshResume() {
        let entries = ResumeStore.entries()
        resumeItems = entries.map { $0.item }
        resumeProgress = Dictionary(uniqueKeysWithValues: entries.compactMap { e in
            e.fraction.map { (e.item.id, $0) }
        })
    }

    /// The page scrolls by focused ROW, never by id
    /// lookup: the same video can sit in two shelves,
    /// and an id lookup always lands on the first
    /// copy, which teleported the page and made the
    /// middle shelf unreachable on screen.
    private func homeScrollTarget(forRow row: Int) -> String? {
        var shelves: [String] = []
        if !resumeItems.isEmpty { shelves.append("shelf-resume") }
        if !items.isEmpty { shelves.append("shelf-popular") }
        if !rankingVisible.isEmpty { shelves.append("shelf-ranking") }
        guard shelves.indices.contains(row) else { return nil }
        if row == 0, resumeItems.isEmpty { return "home-top" }
        return shelves[row]
    }

    private func syncEngine() {
        guard isActive else { return }
        let current = items
        let ranks = rankingVisible
        let resume = resumeItems
        var rows: [[String]] = []
        if !resume.isEmpty { rows.append(resume.map(\.id)) }
        if !current.isEmpty { rows.append(current.map(\.id)) }
        if !ranks.isEmpty { rows.append(ranks.map(\.id)) }
        engine.syncPage(key: "popular",
                        rows: rows,
                        heroCount: 0,
                        onGrid: { id in
                            if let item = resume.first(where: { $0.id == id }) { onSelect(item) }
                            else if let item = current.first(where: { $0.id == id }) { onSelect(item) }
                            else if let item = ranks.first(where: { $0.id == id }) { onSelect(item) }
                        },
                        onHero: { _ in })
    }

    private func loadMore() async {
        guard !loading, !noMore else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await API.popular(page: page + 1)
            page += 1
            noMore = result.noMore
            var seen = Set(items.map(\.id))
            items.append(contentsOf: result.items.filter { seen.insert($0.id).inserted })
            blog("popular loaded total=\(items.count)")
            prefetchArtwork(items)
        } catch {
            blog("popular failed: \(error)")
        }
    }

    private func loadRanking() async {
        do {
            ranking = try await API.ranking(categoryID: 0)
            blog("ranking loaded total=\(ranking.count)")
        } catch {
            blog("ranking failed: \(error)")
        }
    }
}

// MARK: - 关注

struct FollowingView: View {
    let isActive: Bool
    let onSelect: (VideoItem) -> Void
    let onSelectLive: (LiveRoom) -> Void
    let onSeeAll: (String, [VideoItem]) -> Void
    @ObservedObject private var engine = FocusEngine.shared
    @State private var items: [VideoItem] = []
    @State private var liveRooms: [LiveRoom] = []
    @State private var offset = ""
    @State private var hasMore = true
    @State private var loading = false
    @State private var scrollTarget: String?
    @State private var settleTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TV.shelfGap) {
                Text("关注")
                    .font(.system(size: 57, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, TV.pagePadding)
                    .padding(.top, 6)
                if !liveRooms.isEmpty {
                    LiveShelf(title: "正在直播", rooms: liveRooms, selectedID: engine.selectedID,
                              onSelect: onSelectLive)
                        .id("fol-live")
                }
                if items.isEmpty && liveRooms.isEmpty {
                    SkeletonShelf()
                } else if !items.isEmpty {
                    VideoShelf(title: "最新动态", items: items, selectedID: engine.selectedID,
                               onSelect: onSelect,
                               onTitle: { onSeeAll("最新动态", items) })
                        .id("fol-dyn")
                }
                Spacer(minLength: 30)
            }
            .padding(.top, 96)
        }
        .scrollPosition(id: $scrollTarget)
        .onChange(of: engine.selectedID) { _, id in
            guard isActive, let id else { return }
            settleTask?.cancel()
            settleTask = Task {
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                if let hit = items.first(where: { $0.id == id }) { DetailPrefetcher.prefetch(hit) }
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.88), value: scrollTarget)
        .onChange(of: engine.selectedID) { _, id in
            guard isActive else { return }
            if let id {
                scrollTarget = id.hasPrefix("live-") ? "fol-live" : "fol-dyn"
            }
            if id == items.last?.id { Task { await loadMore() } }
        }
        .task {
            if items.isEmpty { await loadMore() }
            if liveRooms.isEmpty { await loadLive() }
            syncEngine()
        }
        .onChange(of: items.count) { _, _ in syncEngine() }
        .onChange(of: liveRooms.count) { _, _ in syncEngine() }
        .onChange(of: isActive) { _, active in if active { syncEngine() } }
    }

    private func syncEngine() {
        guard isActive else { return }
        let videos = items
        let rooms = liveRooms
        var rows: [[String]] = []
        if !rooms.isEmpty { rows.append(rooms.map { "live-\($0.roomID)" }) }
        if !videos.isEmpty { rows.append(videos.map(\.id)) }
        engine.syncPage(key: "following",
                        rows: rows,
                        heroCount: 0,
                        onGrid: { id in
                            if id.hasPrefix("live-"), let roomID = Int(id.dropFirst(5)),
                               let room = rooms.first(where: { $0.roomID == roomID }) {
                                onSelectLive(room)
                            } else if let item = videos.first(where: { $0.id == id }) {
                                onSelect(item)
                            }
                        },
                        onHero: { _ in })
    }

    private func loadLive() async {
        do {
            let result = try await API.liveFollowing(page: 1)
            liveRooms = result.items.filter(\.isLive)
            blog("live following loaded live=\(liveRooms.count) total=\(result.items.count)")
        } catch {
            blog("live following failed: \(error)")
        }
    }

    private func loadMore() async {
        guard !loading, hasMore else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await API.dynamicVideos(offset: offset)
            offset = result.offset
            hasMore = result.hasMore
            var seen = Set(items.map(\.id))
            items.append(contentsOf: result.items.filter { seen.insert($0.id).inserted })
            blog("following loaded total=\(items.count)")
            prefetchArtwork(items)
        } catch {
            blog("following failed: \(error)")
        }
    }
}

// MARK: - 直播

struct LiveView: View {
    let isActive: Bool
    let onSelect: (LiveRoom) -> Void
    @ObservedObject private var engine = FocusEngine.shared
    @State private var rooms: [LiveRoom] = []
    @State private var page = 0
    @State private var hasMore = true
    @State private var loading = false
    @State private var scrollTarget: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TV.shelfGap) {
                Text("直播")
                    .font(.system(size: 57, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, TV.pagePadding)
                    .padding(.top, 6)
                if !rooms.isEmpty {
                    LiveShelf(title: "关注的直播", rooms: rooms, selectedID: engine.selectedID,
                              onSelect: onSelect)
                        .id("live-fol")
                }
                if rooms.isEmpty {
                    Text("暂时没有直播")
                        .font(.system(size: TV.body))
                        .foregroundStyle(TV.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                }
                Spacer(minLength: 30)
            }
            .padding(.top, 96)
        }
        .scrollPosition(id: $scrollTarget)
        .onChange(of: engine.selectedID) { _, id in
            guard isActive, let id, id.hasPrefix("live-") else { return }
            let roomID = Int(id.dropFirst(5)) ?? 0
            if let idx = rooms.firstIndex(where: { $0.roomID == roomID }), idx >= rooms.count - 6 {
                Task { await loadMore() }
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.88), value: scrollTarget)
        .onChange(of: engine.selectedID) { _, id in
            if isActive, id != nil { scrollTarget = "live-fol" }
        }
        .task {
            if rooms.isEmpty { await loadMore() }
            syncEngine()
        }
        .onChange(of: rooms.count) { _, _ in syncEngine() }
        .onChange(of: isActive) { _, active in
            if active {
                page = 0
                hasMore = true
                rooms = []
                Task { await loadMore() }
                syncEngine()
            }
        }
    }

    private func syncEngine() {
        guard isActive else { return }
        let following = rooms
        var rows: [[String]] = []
        if !following.isEmpty { rows.append(following.map { "live-\($0.roomID)" }) }
        engine.syncPage(key: "live",
                        rows: rows,
                        heroCount: 0,
                        onGrid: { id in
                            guard id.hasPrefix("live-"), let roomID = Int(id.dropFirst(5)) else { return }
                            if let room = following.first(where: { $0.roomID == roomID }) { onSelect(room) }
                        },
                        onHero: { _ in })
    }

    private func loadMore() async {
        guard !loading, hasMore else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await API.liveFollowing(page: page + 1)
            page += 1
            hasMore = result.hasMore
            var seen = Set(rooms.map(\.roomID))
            rooms.append(contentsOf: result.items.filter { $0.isLive && seen.insert($0.roomID).inserted })
            blog("live page loaded total=\(rooms.count)")
        } catch {
            blog("live page failed: \(error)")
        }
    }
}

// MARK: - 稍后再看

struct WatchLaterView: View {
    let isActive: Bool
    let onSelect: (VideoItem) -> Void
    @ObservedObject private var engine = FocusEngine.shared
    @State private var items: [VideoItem] = []
    @State private var scrollTarget: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: TV.shelfGap) {
                Text("稍后再看")
                    .font(.system(size: 57, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, TV.pagePadding)
                    .padding(.top, 6)
                if items.isEmpty {
                    Text("稍后再看是空的")
                        .font(.system(size: TV.body))
                        .foregroundStyle(TV.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                } else {
                    VideoShelf(title: "稍后再看", items: items, selectedID: engine.selectedID,
                               onSelect: onSelect)
                        .id("later-shelf")
                    Text("打开视频的详情页，可以把视频移出稍后再看。")
                        .font(.system(size: TV.caption))
                        .foregroundStyle(TV.secondary)
                        .padding(.horizontal, TV.pagePadding)
                }
                Spacer(minLength: 30)
            }
            .padding(.top, 96)
        }
        .scrollPosition(id: $scrollTarget)
        .animation(.spring(response: 0.45, dampingFraction: 0.88), value: scrollTarget)
        .onChange(of: engine.selectedID) { _, id in
            if isActive, id != nil { scrollTarget = "later-shelf" }
        }
        .task { await load(); syncEngine() }
        .onChange(of: items.count) { _, _ in syncEngine() }
        .onChange(of: isActive) { _, active in
            // The list is only true the moment it is
            // fetched: entering the page refetches, so
            // videos removed elsewhere (or watched and
            // dropped) do not linger as ghosts.
            if active { Task { await load() }; syncEngine() }
        }
    }

    private func syncEngine() {
        guard isActive else { return }
        let current = items
        engine.syncPage(key: "watchLater",
                        rows: current.isEmpty ? [] : [current.map(\.id)],
                        heroCount: 0,
                        onGrid: { id in
                            if let item = current.first(where: { $0.id == id }) { onSelect(item) }
                        },
                        onHero: { _ in })
    }

    private func load() async {
        do {
            items = try await API.watchLater()
            blog("watchLater loaded total=\(items.count)")
            prefetchArtwork(items)
        } catch {
            blog("watchLater failed: \(error)")
        }
    }
}

// MARK: - 我的

struct MineView: View {
    let isActive: Bool
    let onSelect: (VideoItem) -> Void
    @ObservedObject private var engine = FocusEngine.shared
    @EnvironmentObject private var account: AccountStore
    @State private var history: [HistoryEntry] = []
    @State private var folders: [FavFolder] = []
    @State private var openFolder: FavFolder?
    @ObservedObject private var bridge = BridgeManager.shared
    @State private var scrollTarget: String?
    @State private var folderScrollID: String?
    @State private var folderCovers: [Int: String] = [:]

    private var displayName: String {
        if case .signedIn(let name) = account.state { return name }
        return "mid \(account.mid)"
    }

    private var historyItems: [VideoItem] { history.map(\.item) }

    var body: some View {
        Group {
            if let openFolder {
                FolderContentsView(folder: openFolder, isActive: isActive, onSelect: onSelect) {
                    self.openFolder = nil
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: TV.shelfGap) {
                        header
                        if !historyItems.isEmpty {
                            VideoShelf(title: "历史记录", items: historyItems, selectedID: engine.selectedID,
                                       progress: { item in progress(for: item) },
                                       onSelect: onSelect)
                                .id("mine-history")
                        }
                        if !folders.isEmpty {
                            folderShelf
                                .id("mine-folders")
                        }
                        remoteSection
                        Spacer(minLength: 30)
                    }
                    .padding(.top, 96)
                }
                .scrollPosition(id: $scrollTarget)
        .animation(.spring(response: 0.45, dampingFraction: 0.88), value: scrollTarget)
                .onChange(of: engine.selectedID) { _, id in
                    guard isActive, let id else { return }
                    if id.hasPrefix("folder-") { scrollTarget = "mine-folders" }
                    else { scrollTarget = "mine-history" }
                }
            }
        }
        .task { await load(); syncEngine() }
        .onChange(of: history.count) { _, _ in syncEngine() }
        .onChange(of: folders.count) { _, _ in syncEngine() }
        .onChange(of: isActive) { _, active in if active { syncEngine() } }
        .onChange(of: openFolder?.id) { _, _ in syncEngine() }
    }

    private func syncEngine() {
        guard isActive, openFolder == nil else { return }
        let entries = historyItems
        let currentFolders = folders
        var rows: [[String]] = []
        if !entries.isEmpty { rows.append(entries.map(\.id)) }
        if !currentFolders.isEmpty { rows.append(currentFolders.map { "folder-\($0.id)" }) }
        engine.syncPage(key: "mine",
                        rows: rows,
                        heroCount: 0,
                        onGrid: { id in
                            if id.hasPrefix("folder-"), let fid = Int(id.dropFirst(7)),
                               let folder = currentFolders.first(where: { $0.id == fid }) {
                                openFolder = folder
                            } else if let item = entries.first(where: { $0.id == id }) {
                                onSelect(item)
                            }
                        },
                        onHero: { _ in })
    }

    private var header: some View {
        HStack(spacing: 24) {
            CachedImage(url: httpsURL(account.faceURL))
                .frame(width: 96, height: 96)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 6) {
                Text(displayName)
                    .font(.system(size: 38, weight: .semibold))
                    .foregroundStyle(.white)
                Text("UID \(account.mid)")
                    .font(.system(size: TV.caption))
                    .foregroundStyle(TV.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, TV.pagePadding)
    }

    private var folderShelf: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("我的收藏")
                .font(.system(size: TV.shelfTitle, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, TV.pagePadding)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: TV.cardSpacing) {
                    ForEach(folders) { folder in
                        FolderCardView(folder: folder, coverRaw: folderCovers[folder.id],
                                       focused: engine.selectedID == "folder-\(folder.id)") {
                            openFolder = folder
                        }
                        .id("folder-\(folder.id)")
                    }
                }
                .padding(.horizontal, TV.pagePadding)
                .padding(.vertical, 30)
            }
            .scrollPosition(id: $folderScrollID, anchor: .center)
            .onChange(of: engine.selectedID) { _, id in
                if let id, id.hasPrefix("folder-") { folderScrollID = id }
            }
        }
    }

    private var remoteSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Circle()
                    .fill(bridge.state == .ready ? Color.green : Color.orange)
                    .frame(width: 12, height: 12)
                Text(bridge.state == .ready ? "遥控已就绪" : (bridge.state == .starting ? "遥控启动中…" : "遥控未运行"))
                    .font(.system(size: TV.caption))
                    .foregroundStyle(.white.opacity(0.85))
            }
            Text("在 iPhone 上打开「遥控器」，选择这台 Mac 即可控制。")
                .font(.system(size: TV.caption))
                .foregroundStyle(TV.secondary)
            if !BridgeManager.accessibilityTrusted {
                Text("还差一步：给 BiliTV 开一次「辅助功能」权限，遥控按键才能送进来（系统设置 → 隐私与安全性 → 辅助功能里打开 BiliTV）。")
                    .font(.system(size: TV.caption))
                    .foregroundStyle(.orange.opacity(0.9))
                Button("开启权限") { requestAccessibilityTrust() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, TV.pagePadding)
    }

    private func progress(for item: VideoItem) -> Double? {
        guard let entry = history.first(where: { $0.item.id == item.id }),
              entry.progress > 0, item.duration > 0 else { return nil }
        return Double(entry.progress) / Double(item.duration)
    }

    private func load() async {
        do {
            let result = try await API.history(after: API.HistoryCursor())
            history = result.items.filter { !$0.item.bvid.isEmpty && $0.item.epID == 0 }
            blog("mine history loaded \(history.count)")
        } catch {
            blog("mine history failed: \(error)")
        }
        do {
            folders = try await API.favFolders(mid: account.mid)
            blog("mine folders loaded \(folders.count)")
            // Folder covers are often empty in the list response;
            // borrow the first video's cover so the card never
            // sits blank.
            for folder in folders where folder.cover.isEmpty {
                if let contents = try? await API.folderContents(folder, page: 1),
                   let first = contents.items.first {
                    folderCovers[folder.id] = first.cover
                }
            }
        } catch {
            blog("mine folders failed: \(error)")
        }
    }
}

// MARK: - 收藏夹内容

struct FolderContentsView: View {
    let folder: FavFolder
    let isActive: Bool
    let onSelect: (VideoItem) -> Void
    let onBack: () -> Void
    @ObservedObject private var engine = FocusEngine.shared
    @State private var items: [VideoItem] = []
    @State private var page = 0
    @State private var hasMore = true
    @State private var loading = false
    @State private var scrollTarget: String?
    @State private var modalToken = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                HStack(spacing: 22) {
                    TVButton(title: "返回", icon: "chevron.left", focused: engine.zone == .hero) { onBack() }
                    Text(folder.title)
                        .font(.system(size: 57, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, TV.pagePadding)
                if items.isEmpty {
                    Text("这个收藏夹是空的")
                        .font(.system(size: TV.body))
                        .foregroundStyle(TV.secondary)
                        .padding(.horizontal, TV.pagePadding)
                } else {
                    CardGrid(items: items, selectedID: engine.selectedID, onSelect: onSelect)
                }
                Spacer(minLength: 30)
            }
            .padding(.top, 84)
        }
        .scrollPosition(id: $scrollTarget)
        .animation(.spring(response: 0.45, dampingFraction: 0.88), value: scrollTarget)
        .onChange(of: engine.selectedID) { _, id in
            if isActive { scrollTarget = id }
        }
        .onAppear {
            modalToken = FocusEngine.shared.claimModal { code in
                if code == 53 { onBack(); return true }
                return false
            }
        }
        .onDisappear { FocusEngine.shared.releaseModal(modalToken) }
        .task { if items.isEmpty { await loadMore() }; syncEngine() }
        .onChange(of: items.count) { _, _ in syncEngine() }
        .onChange(of: isActive) { _, active in if active { syncEngine() } }
    }

    private func syncEngine() {
        guard isActive else { return }
        let current = items
        engine.syncPage(key: "folder-\(folder.id)",
                        rows: current.map(\.id).chunked(into: TV.columns),
                        heroCount: 1,
                        onGrid: { id in
                            if let item = current.first(where: { $0.id == id }) { onSelect(item) }
                        },
                        onHero: { _ in onBack() })
    }

    private func loadMore() async {
        guard !loading, hasMore else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await API.folderContents(folder, page: page + 1)
            page += 1
            hasMore = result.hasMore
            var seen = Set(items.map(\.id))
            items.append(contentsOf: result.items.filter { seen.insert($0.id).inserted })
            blog("folder \(folder.id) loaded total=\(items.count)")
        } catch {
            blog("folder failed: \(error)")
        }
    }
}

// MARK: - 搜索

struct SearchView: View {
    let isActive: Bool
    let onSelect: (VideoItem) -> Void
    @ObservedObject private var engine = FocusEngine.shared
    @State private var query = ""
    @State private var hot: [String] = []
    @State private var results: [VideoItem] = []
    @State private var searchedWord = ""
    @State private var searching = false
    @State private var scrollTarget: String?
    @FocusState private var fieldFocused: Bool
    @State private var fieldActive = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 44) {
                TextField("搜索视频…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 38))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 26)
                    .padding(.vertical, 18)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, TV.pagePadding)
                    .focused($fieldFocused)
                    .onSubmit { runSearch(query) }
                if !hot.isEmpty && results.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("热门搜索")
                            .font(.system(size: TV.shelfTitle, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, TV.pagePadding)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 16) {
                                ForEach(hot, id: \.self) { word in
                                    Text(word)
                                        .font(.system(size: TV.body, weight: .medium))
                                        .foregroundStyle(engine.selectedID == "chip-\(word)" ? Color.black : Color.white)
                                        .padding(.horizontal, 24)
                                        .padding(.vertical, 12)
                                        .background(engine.selectedID == "chip-\(word)" ? Color.white : Color.white.opacity(0.14), in: Capsule())
                                        .onTapGesture { runSearch(word) }
                                        .id("chip-\(word)")
                                }
                            }
                            .padding(.horizontal, TV.pagePadding)
                            .padding(.vertical, 26)
                        }
                    }
                }
                if searching {
                    ProgressView("正在搜索…")
                        .foregroundStyle(.white.opacity(0.7))
                        .padding(.horizontal, TV.pagePadding)
                } else if !results.isEmpty {
                    CardGrid(items: results, selectedID: engine.selectedID, onSelect: onSelect)
                } else if !searchedWord.isEmpty {
                    Text("没有找到「\(searchedWord)」相关的视频")
                        .font(.system(size: TV.body))
                        .foregroundStyle(TV.secondary)
                        .padding(.horizontal, TV.pagePadding)
                }
                Spacer(minLength: 30)
            }
            .padding(.top, 84)
        }
        .scrollPosition(id: $scrollTarget)
        .animation(.spring(response: 0.45, dampingFraction: 0.88), value: scrollTarget)
        .onChange(of: engine.selectedID) { _, id in
            if isActive { scrollTarget = id }
        }
        .onChange(of: fieldFocused) { _, f in fieldActive = f }
        .task {
            if hot.isEmpty { hot = (try? await API.hotSearch()) ?? [] }
            syncEngine()
        }
        .onChange(of: hot.count) { _, _ in syncEngine() }
        .onChange(of: results.count) { _, _ in syncEngine() }
        .onChange(of: isActive) { _, active in if active { syncEngine() } }
    }

    private func syncEngine() {
        guard isActive else { return }
        let chips = hot
        let found = results
        var rows: [[String]] = []
        if !chips.isEmpty && found.isEmpty { rows.append(chips.map { "chip-\($0)" }) }
        rows += found.map(\.id).chunked(into: TV.columns)
        engine.syncPage(key: "search",
                        rows: rows,
                        heroCount: 0,
                        onGrid: { id in
                            if fieldActive { return }
                            if id.hasPrefix("chip-") {
                                runSearch(String(id.dropFirst(5)))
                            } else if let item = found.first(where: { $0.id == id }) {
                                onSelect(item)
                            }
                        },
                        onHero: { _ in })
    }

    private func runSearch(_ word: String) {
        let keyword = word.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return }
        query = keyword
        fieldFocused = false
        searching = true
        Task {
            do {
                let result = try await API.searchVideos(keyword, page: 1)
                results = result.items
                searchedWord = keyword
                blog("search '\(keyword)' total=\(result.items.count)")
            } catch {
                blog("search failed: \(error)")
            }
            searching = false
        }
    }
}

// MARK: - 货架整页（查看全部）

struct ShelfAllView: View {
    let shelf: ShelfAll
    let onSelect: (VideoItem) -> Void
    let onBack: () -> Void
    @ObservedObject private var engine = FocusEngine.shared
    @State private var scrollTarget: String?
    @State private var modalToken = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 40) {
                Text(shelf.title)
                    .font(.system(size: 57, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, TV.pagePadding)
                CardGrid(items: shelf.items, selectedID: engine.selectedID, onSelect: onSelect)
                Spacer(minLength: 30)
            }
            .padding(.top, 84)
        }
        .scrollPosition(id: $scrollTarget)
        .animation(.spring(response: 0.45, dampingFraction: 0.88), value: scrollTarget)
        .onChange(of: engine.selectedID) { _, id in scrollTarget = id }
        .onAppear {
            modalToken = FocusEngine.shared.claimModal { code in
                if code == 53 { onBack(); return true }
                return false
            }
            syncEngine()
        }
        .onDisappear { FocusEngine.shared.releaseModal(modalToken) }
    }

    private func syncEngine() {
        let current = shelf.items
        engine.syncPage(key: "shelfAll-\(shelf.title)",
                        rows: current.map(\.id).chunked(into: TV.columns),
                        heroCount: 0,
                        onGrid: { id in
                            if let item = current.first(where: { $0.id == id }) { onSelect(item) }
                        },
                        onHero: { _ in })
    }
}
