//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import SwiftUI
import AppKit
import AVFoundation
import BiliKit

@main
struct BiliTVApp: App {
    @StateObject private var account = AccountStore()

    init() {
        let screens = NSScreen.screens.map(\.localizedName).joined(separator: ", ")
        blog("launch screens: [\(screens)] eligibleForHDRPlayback=\(AVPlayer.eligibleForHDRPlayback)")
        // The native-remote bridge (atv-core) lives in the app now.
        BridgeManager.shared.start()
        KeyRouter.shared.install()
        // The display stays awake while this app is in
        // use, and sleeps normally again the moment it
        // is not the active app anymore.
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            DisplaySleepGuard.shared.setAppActive(true)
        }
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            DisplaySleepGuard.shared.setAppActive(false)
        }
        DisplaySleepGuard.shared.setAppActive(true)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .scrollDisabled(true)
                .environmentObject(account)
                .preferredColorScheme(.dark)
                .frame(minWidth: 1150, minHeight: 720)
                .task { await account.bootstrap() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
    }
}

/// Sidebar sections, in Apple's order: profile, search, then the
/// content sections. The sidebar itself is fixed, like theirs.
enum Tab: String, CaseIterable {
    case search = "搜索"
    case popular = "热门"
    case following = "关注"
    case live = "直播"
    case watchLater = "稍后再看"
    case mine = "我的"
    case settings = "设置"

    var icon: String {
        switch self {
        case .search: return "magnifyingglass"
        case .popular: return "house"
        case .following: return "person.2"
        case .live: return "dot.radiowaves.left.and.right"
        case .watchLater: return "clock"
        case .mine: return "books.vertical"
        case .settings: return "gearshape"
        }
    }

    /// Row index in the sidebar (row 0 is the profile).
    var sidebarRow: Int {
        switch self {
        case .search: return 1
        case .popular: return 2
        case .following: return 3
        case .live: return 4
        case .watchLater: return 5
        case .mine: return 6
        case .settings: return 7
        }
    }
}

/// What the player should play: a video, its parts, and where to start.
struct PlayRequest {
    var item: VideoItem
    var pages: [VideoPage]
    var pageIndex: Int
}

/// A shelf's full list, shown as a grid page.
struct ShelfAll: Identifiable {
    let id = UUID()
    let title: String
    let items: [VideoItem]
}

struct RootView: View {
    @EnvironmentObject private var account: AccountStore
    @State private var tab: Tab = .popular
    @State private var detailItem: VideoItem?
    @State private var playRequest: PlayRequest?
    @State private var liveRoom: LiveRoom?
    @State private var shelfAll: ShelfAll?
    @ObservedObject private var engine = FocusEngine.shared

    var body: some View {
        ZStack {
            TV.background.ignoresSafeArea()
            switch account.state {
            case .loading:
                ProgressView("正在载入…")
                    .foregroundStyle(.white)
            case .signedOut:
                QRLoginView()
            case .signedIn:
                // The home layer never unmounts: detail,
                // player and live are overlays on top of it.
                // Unmounting destroyed every page's state on
                // each trip into a video, and coming back
                // reloaded and re-flashed the whole home —
                // the single biggest source of "loading
                // feel" (DanmuTV/Apple keep the browse stack
                // alive under the player too).
                ZStack {
                    homeLayer
                    if let liveRoom {
                        LivePlayerView(room: liveRoom) {
                            self.liveRoom = nil
                        }
                    } else if let playRequest {
                        PlayerView(request: playRequest) {
                            self.playRequest = nil
                            NotificationCenter.default.post(name: .biliPlayerClosed, object: nil)
                        }
                    } else if let detailItem {
                        DetailView(item: detailItem,
                                   onBack: { self.detailItem = nil },
                                   onSelect: { self.detailItem = $0 },
                                   onPlay: { self.playRequest = $0 })
                    }
                }
            }
        }
        .task { registerSidebar() }
        .onChange(of: tab) { _, t in engine.noteSidebarSelected(t.sidebarRow) }
        .onChange(of: detailItem?.id) { _, _ in syncSuspended() }
        .onChange(of: playRequest?.item.id) { _, _ in syncSuspended() }
        .onChange(of: liveRoom?.roomID) { _, _ in syncSuspended() }
    }

    // MARK: home layer (pages + sidebar)

    private var homeLayer: some View {
        ZStack(alignment: .topLeading) {
            ZStack {
                page(.search) { SearchView(isActive: active(.search), onSelect: { detailItem = $0 }) }
                page(.popular) { HomeView(isActive: active(.popular),
                                          onSelect: { detailItem = $0 },
                                          onSeeAll: { shelfAll = ShelfAll(title: $0, items: $1) }) }
                page(.following) { FollowingView(isActive: active(.following),
                                                 onSelect: { detailItem = $0 },
                                                 onSelectLive: { liveRoom = $0 },
                                                 onSeeAll: { shelfAll = ShelfAll(title: $0, items: $1) }) }
                page(.live) { LiveView(isActive: active(.live), onSelect: { liveRoom = $0 }) }
                page(.watchLater) { WatchLaterView(isActive: active(.watchLater), onSelect: { detailItem = $0 }) }
                page(.mine) { MineView(isActive: active(.mine), onSelect: { detailItem = $0 }) }
                page(.settings) { SettingsView(isActive: active(.settings)) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let shelfAll {
                ShelfAllView(shelf: shelfAll,
                             onSelect: { detailItem = $0 },
                             onBack: { self.shelfAll = nil })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TV.background)
                    .zIndex(2)
            }

            if !engine.sidebarOpen {
                indicator
                    .zIndex(3)
            }

            if engine.sidebarOpen {
                sidebar
                    .zIndex(4)
                    .transition(.move(edge: .leading))
            }
        }
        .animation(.easeOut(duration: 0.22), value: engine.sidebarOpen)
    }

    /// A page receives the focus engine only while it is the visible
    /// one and no see-all grid covers it.
    private func active(_ t: Tab) -> Bool {
        tab == t && shelfAll == nil
    }

    /// Pages stay alive across section switches (state, scroll
    /// position and images persist); only the selected one shows.
    @ViewBuilder
    private func page<Content: View>(_ t: Tab, @ViewBuilder content: () -> Content) -> some View {
        content()
            .opacity(tab == t ? 1 : 0)
            .allowsHitTesting(tab == t)
            .disabled(tab != t)
            .accessibilityHidden(tab != t)
    }

    private func registerSidebar() {
        engine.registerSidebar(count: 8) { row in
            switch row {
            case 0, 6: tab = .mine
            case 1: tab = .search
            case 2: tab = .popular
            case 3: tab = .following
            case 4: tab = .live
            case 5: tab = .watchLater
            case 7: tab = .settings
            default: break
            }
            shelfAll = nil
            blog("sidebar select row=\(row) tab=\(tab.rawValue)")
        }
        engine.noteSidebarSelected(tab.sidebarRow)
    }

    private func syncSuspended() {
        engine.suspended = detailItem != nil || playRequest != nil || liveRoom != nil
    }

    // MARK: sidebar pieces

    /// The small pill at the top-left that is all you see of the
    /// sidebar until you summon it (Back, or left at the edge, or
    /// a click here).
    private var indicator: some View {
        Button { engine.openSidebar() } label: {
            HStack(spacing: 12) {
                CachedImage(url: httpsURL(account.faceURL))
                    .frame(width: 38, height: 38)
                    .clipShape(Circle())
                Text(tab.rawValue)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(Color.black.opacity(0.45), in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.leading, TV.pagePadding)
        .padding(.top, 20)
    }

    private var displayName: String {
        if case .signedIn(let name) = account.state { return name }
        return "mid \(account.mid)"
    }

    private var sidebar: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                sidebarProfileRow
                ForEach(Tab.allCases, id: \.self) { t in
                    sidebarRowView(row: t.sidebarRow, icon: t.icon, title: t.rawValue, isCurrent: tab == t)
                }
                Spacer()
            }
            .padding(.horizontal, 30)
            .padding(.top, 64)
            .padding(.bottom, 30)
            .frame(width: 470)
            .frame(maxHeight: .infinity)
            .background(Color(white: 0.07).opacity(0.96))
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { engine.closeSidebar() }
        }
    }

    private var sidebarProfileRow: some View {
        let focused = engine.sidebarIndex == 0
        return Button { selectSidebarRow(0) } label: {
            HStack(spacing: 18) {
                CachedImage(url: httpsURL(account.faceURL))
                    .frame(width: 72, height: 72)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(displayName)
                        .font(.system(size: 31, weight: .semibold))
                        .lineLimit(1)
                    Text("账号")
                        .font(.system(size: 23))
                        .foregroundStyle(focused ? Color.black.opacity(0.65) : TV.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(focused ? Color.white : Color.clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(focused ? Color.black : Color.white)
        }
        .buttonStyle(.plain)
        .onHover { if $0 { engine.sidebarIndex = 0 } }
        .padding(.bottom, 26)
    }

    private func sidebarRowView(row: Int, icon: String, title: String, isCurrent: Bool) -> some View {
        let focused = engine.sidebarIndex == row
        return Button { selectSidebarRow(row) } label: {
            HStack(spacing: 18) {
                Image(systemName: icon)
                    .font(.system(size: 30))
                    .frame(width: 44)
                Text(title)
                    .font(.system(size: TV.body, weight: isCurrent ? .semibold : .medium))
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .background(focused ? Color.white : Color.clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .foregroundStyle(focused ? Color.black : (isCurrent ? Color.white : Color.white.opacity(0.75)))
        }
        .buttonStyle(.plain)
        .onHover { if $0 { engine.sidebarIndex = row } }
    }

    private func selectSidebarRow(_ row: Int) {
        engine.sidebarIndex = row
        engine.closeSidebar()
        switch row {
        case 0, 6: tab = .mine
        case 1: tab = .search
        case 2: tab = .popular
        case 3: tab = .following
        case 4: tab = .live
        case 5: tab = .watchLater
        case 7: tab = .settings
        default: break
        }
        shelfAll = nil
    }
}

struct QRLoginView: View {
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        VStack(spacing: 22) {
            Text("哔哩哔哩")
                .font(.system(size: 40, weight: .bold))
                .foregroundStyle(.white)
            if let image = account.qrImage {
                Image(nsImage: image)
                    .resizable()
                    .frame(width: 240, height: 240)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                ProgressView()
                    .frame(width: 240, height: 240)
            }
            Text(account.qrStatus.isEmpty ? "正在生成二维码…" : account.qrStatus)
                .font(.system(size: 16))
                .foregroundStyle(.white.opacity(0.7))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { account.startQRLogin() }
        .onDisappear { account.cancelQRLogin() }
    }
}
