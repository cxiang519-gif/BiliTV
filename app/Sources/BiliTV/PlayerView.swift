//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import SwiftUI
import AVKit
import AVFoundation
import BiliKit

/// Full-screen playback. The visible chrome IS the system's:
/// AVPlayerView's floating controls (the native macOS bar) —
/// BiliTV adds no bar of its own. Remote keys map onto the same
/// operations: center toggles play, left/right skip 10 seconds,
/// swipe down toggles danmaku, swipe up opens a small settings
/// panel (rate / quality / volume / danmaku / parts).
struct PlayerView: View {
    let request: PlayRequest
    let onClose: () -> Void

    @StateObject private var model = PlayerModel()
    @State private var modalToken = 0
    @State private var chromeVisible = true
    @State private var lastInteraction = Date()
    @State private var panelOpen = false
    @State private var panelDragAcc = 0.0
    @State private var panelRow = 0
    @State private var panelExpanded: Int?
    @State private var panelOption = 0
    @State private var scrubTarget: Double?
    @State private var scrubBase: Double = 0
    @State private var scrubTotalDX: Double = 0
    @State private var scrubLastCommit: Double = 0
    @State private var scrubIdle: Task<Void, Never>?
    @State private var lastScrubEnd = Date.distantPast
    @State private var centerFlash: String?
    @State private var centerFlashStamp = 0
    @State private var skipFlash: String?
    @State private var flashLeft = true
    @State private var flashStamp = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player = model.player {
                AVPlayerViewRepresentable(player: player)
                    .ignoresSafeArea()
                if model.danmakuOn, !model.danmaku.isEmpty {
                    DanmakuView(items: model.filteredDanmaku, player: player, fontScale: model.danmakuScale,
                                opacity: model.danmakuOpacity, areaFraction: model.danmakuAreaFraction)
                        .ignoresSafeArea()
                }
            } else if let error = model.error {
                VStack(spacing: 14) {
                    Text("播放失败")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(error)
                        .font(.system(size: 16))
                        .foregroundStyle(.white.opacity(0.65))
                    Button("返回", action: onClose)
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("正在加载…")
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let skipFlash {
                HStack {
                    if flashLeft { flashView(skipFlash) }
                    Spacer()
                    if !flashLeft { flashView(skipFlash) }
                }
                .padding(.horizontal, 130)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let centerFlash {
                VStack {
                    Text(centerFlash)
                        .font(.system(size: TV.body, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 26)
                        .padding(.vertical, 14)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(.top, 110)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
            if panelOpen, model.player != nil {
                panel
                    .transition(.opacity)
            } else if chromeVisible, model.player != nil {
                VStack {
                    Spacer()
                    chrome
                }
                .transition(.opacity)
            }
        }
        .onContinuousHover { phase in
            if case .active = phase { poke() }
        }
        .onAppear {
            modalToken = FocusEngine.shared.claimModal { code in
                if panelOpen {
                    if let expanded = panelExpanded {
                        switch code {
                        case 126, 123: panelOption = max(panelOption - 1, 0)
                        case 125, 124: panelOption = min(panelOption + 1, panelOptionCount(expanded) - 1)
                        case 36, 49:
                            applyPanelOption(expanded, panelOption)
                            panelExpanded = nil
                            blog("panel option applied row=\(expanded) option=\(panelOption)")
                        case 53: panelExpanded = nil; blog("panel expand cancel")
                        default: break
                        }
                        poke()
                        return true
                    }
                    switch code {
                    case 123: panelAdjust(-1)
                    case 124: panelAdjust(1)
                    case 126: panelUp()
                    case 125: panelRow = min(panelRow + 1, panelRowCount - 1)
                    case 36, 49:
                        if isExpandableRow(panelRow) {
                            panelExpanded = panelRow
                            panelOption = currentOptionIndex(panelRow)
                            blog("panel expand row=\(panelRow)")
                        } else {
                            panelAdjust(1)
                        }
                    case 53: panelOpen = false; blog("panel close")
                    default: break
                    }
                    poke()
                    return true
                }
                switch code {
                case 53: onClose(); return true
                case 36, 49: model.togglePlayPause(); poke(); return true
                case 123: if Date().timeIntervalSince(lastScrubEnd) < 0.6 { return true }; model.seekBy(-10); flash("-10", left: true); poke(); return true
                case 124: if Date().timeIntervalSince(lastScrubEnd) < 0.6 { return true }; model.seekBy(10); flash("+10", left: false); poke(); return true
                case 125:
                    model.danmakuOn.toggle()
                    UserDefaults.standard.set(model.danmakuOn, forKey: "danmakuOn")
                    flashCenter(model.danmakuOn ? "弹幕已开" : "弹幕已关")
                    blog("danmaku toggle on=\(model.danmakuOn)")
                    poke()
                    return true
                case 126, 64: panelOpen = true; panelRow = 0; panelExpanded = nil; blog("panel open"); poke(); return true
                default: return false
                }
            }
        }
        .task {
            await model.start(request: request)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Date().timeIntervalSince(lastInteraction) > 4, model.isPlaying, !panelOpen {
                    withAnimation { chromeVisible = false }
                }
            }
        }
        .onAppear { FocusEngine.shared.scrubHandler = { dx in handleDrag(dx) } }
        .onDisappear {
            FocusEngine.shared.releaseModal(modalToken)
            FocusEngine.shared.scrubHandler = nil
            scrubIdle?.cancel()
            model.stop()
        }
    }

    private func handleDrag(_ dx: Double) -> Bool {
        if panelOpen {
            panelDragAcc += dx
            // Firmer than shelf stepping: changing a value
            // must be a deliberate swipe, not drift.
            let stride = 90.0
            while abs(panelDragAcc) >= stride {
                let dir = panelDragAcc > 0 ? 1 : -1
                panelDragAcc -= Double(dir) * stride
                if let expanded = panelExpanded {
                    panelOption = min(max(panelOption + dir, 0), panelOptionCount(expanded) - 1)
                } else {
                    panelAdjust(dir)
                }
            }
            poke()
            return true
        }
        handleScrub(dx)
        return true
    }

    private func flash(_ text: String, left: Bool) {
        skipFlash = text
        flashLeft = left
        flashStamp += 1
        let stamp = flashStamp
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            if flashStamp == stamp { skipFlash = nil }
        }
    }

    private func flashCenter(_ text: String) {
        centerFlash = text
        centerFlashStamp += 1
        let stamp = centerFlashStamp
        Task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            if centerFlashStamp == stamp { centerFlash = nil }
        }
    }

    private func flashView(_ text: String) -> some View {
        VStack(spacing: 2) {
            Image(systemName: text.hasPrefix("-") ? "gobackward" : "goforward")
                .font(.system(size: 54, weight: .semibold))
            Text("\(text) 秒")
                .font(.system(size: 29, weight: .medium))
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.8), radius: 10)
    }

    private func poke() {
        lastInteraction = Date()
        if !chromeVisible {
            withAnimation { chromeVisible = true }
        }
    }

    // MARK: bottom timeline chrome (tvOS style; the system's own
    // floating bar is disabled via controlsStyle = .none)

    /// What the timeline shows: the scrub target while a drag
    /// is in flight, the real position otherwise.
    private var displaySec: Double { scrubTarget ?? model.nowSec }

    private var chrome: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Text(request.item.title)
                    .font(.system(size: TV.caption, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if model.pages.count > 1 {
                    Text("第 \(model.pageIndex + 1) P · \(model.pages[model.pageIndex].part)")
                        .font(.system(size: TV.caption))
                        .foregroundStyle(TV.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if !model.isPlaying {
                    Label("已暂停", systemImage: "pause.fill")
                        .font(.system(size: TV.caption, weight: .medium))
                        .foregroundStyle(.white)
                }
            }
            HStack(spacing: 18) {
                Text(formatDuration(Int(displaySec)))
                    .font(.system(size: TV.caption))
                    .foregroundStyle(.white)
                    .frame(width: 110, alignment: .leading)
                timelineBar
                Text("-" + formatDuration(Int(max(model.durSec - displaySec, 0))))
                    .font(.system(size: TV.caption))
                    .foregroundStyle(.white)
                    .frame(width: 110, alignment: .trailing)
            }
        }
        .padding(.horizontal, TV.pagePadding)
        .padding(.top, 60)
        .padding(.bottom, 44)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.62)], startPoint: .top, endPoint: .bottom)
        )
    }

    private var timelineBar: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let played = model.durSec > 0 ? min(max(displaySec / model.durSec, 0), 1) : 0
            let buffered = model.durSec > 0 ? min(max(model.bufSec / model.durSec, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.25)).frame(height: 6)
                Capsule().fill(Color.white.opacity(0.35))
                    .frame(width: width * CGFloat(buffered), height: 6)
                Capsule().fill(Color.white)
                    .frame(width: width * CGFloat(played), height: 6)
                Circle().fill(Color.white)
                    .frame(width: 16, height: 16)
                    .offset(x: width * CGFloat(played) - 8)
            }
            .frame(height: 16)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onEnded { value in
                        let fraction = min(max(value.location.x / width, 0), 1)
                        if model.durSec > 0 {
                            model.seekAbsolute(fraction * model.durSec)
                            poke()
                        }
                    }
            )
        }
        .frame(height: 16)
    }

    // MARK: settings panel (Up key): rate / quality / volume / danmaku / parts

    /// Scrubbing, tvOS-style: the drag moves a target playhead
    /// and the timeline follows the finger immediately; the
    /// player itself seeks only when the target has moved a
    /// good distance or the drag settles — never a seek storm.
    private func handleScrub(_ dx: Double) {
        guard model.durSec > 0 else { return }
        if scrubTarget == nil {
            scrubBase = model.nowSec
            scrubTotalDX = 0
            scrubLastCommit = scrubBase
            scrubTarget = scrubBase
            blog("scrub begin")
        }
        scrubTotalDX += dx
        let dur = model.durSec
        let target = min(max(scrubBase + scrubTotalDX * 0.0006 * dur, 0), dur)
        scrubTarget = target
        lastScrubEnd = Date()
        poke()
        scrubIdle?.cancel()
        scrubIdle = Task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            if let target = scrubTarget {
                model.seekAbsolute(target)
                blog("scrub commit t=\(Int(target))")
                lastScrubEnd = Date()
            }
            scrubTarget = nil
        }
    }

    private var panel: some View {
        HStack {
            Spacer()
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(request.item.title)
                        .font(.system(size: TV.cardTitle, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text("\(request.item.ownerName) · 总时长 \(formatDuration(Int(model.durSec))) · 当前清晰度 \(model.currentQualityName)")
                        .font(.system(size: TV.caption))
                        .foregroundStyle(TV.secondary)
                    if model.pages.count > 1 {
                        Text("第 \(model.pageIndex + 1) P · \(model.pages[model.pageIndex].part)")
                            .font(.system(size: TV.caption))
                            .foregroundStyle(TV.secondary)
                    }
                }
                if let expanded = panelExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(0..<panelOptionCount(expanded), id: \.self) { option in
                            panelOptionView(expanded, option)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        panelRowView(0, "倍速", "\(trimRate(model.rate))×", expandable: true) { expandRow(0) }
                        panelRowView(1, "清晰度", model.currentQualityName, expandable: true) { expandRow(1) }
                        panelRowView(2, "弹幕", model.danmakuOn ? "开" : "关") {
                            model.danmakuOn.toggle()
                            UserDefaults.standard.set(model.danmakuOn, forKey: "danmakuOn")
                        }
                        panelRowView(3, "弹幕透明度", "\(Int(PlayerModel.danmakuOpacitySteps[min(max(model.danmakuOpacityIdx, 0), 3)] * 100))%") { panelRow = 3; panelAdjust(1) }
                        panelRowView(4, "弹幕密度", PlayerModel.danmakuDensityNames[min(max(model.danmakuDensityIdx, 0), 2)]) { panelRow = 4; panelAdjust(1) }
                        panelRowView(5, "显示区域", PlayerModel.danmakuAreaNames[min(max(model.danmakuAreaIdx, 0), 2)]) { panelRow = 5; panelAdjust(1) }
                        if model.pages.count > 1 {
                            panelRowView(6, "选集", "P\(model.pageIndex + 1) / \(model.pages.count)", expandable: true) { expandRow(6) }
                        }
                    }
                }
            }
            .padding(22)
            .frame(width: 400, alignment: .leading)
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
    }

    private func panelRowView(_ row: Int, _ label: String, _ value: String,
                              expandable: Bool = false, onTap: (() -> Void)? = nil) -> some View {
        let focused = panelRow == row && panelExpanded == nil
        return HStack {
            Text(label)
                .font(.system(size: TV.body))
            Spacer()
            Text(value)
                .font(.system(size: TV.body, weight: .medium))
            if expandable {
                Image(systemName: "chevron.right")
                    .font(.system(size: 22, weight: .semibold))
            }
        }
        .foregroundStyle(focused ? Color.black : Color.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(focused ? Color.white : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture { panelRow = row; onTap?() }
    }

    private func panelOptionView(_ row: Int, _ option: Int) -> some View {
        let focused = panelOption == option
        let isCurrent = currentOptionIndex(row) == option
        return HStack {
            Text(panelOptionLabel(row, option))
                .font(.system(size: TV.body))
            Spacer()
            if isCurrent {
                Image(systemName: "checkmark")
                    .font(.system(size: 24, weight: .semibold))
            }
        }
        .foregroundStyle(focused ? Color.black : Color.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(focused ? Color.white : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            panelOption = option
            applyPanelOption(row, option)
            panelExpanded = nil
        }
    }

    // MARK: direct-select (Return on a row opens its option list)

    private func isExpandableRow(_ row: Int) -> Bool {
        row == 0 || row == 1 || (row == 6 && model.pages.count > 1)
    }

    private func expandRow(_ row: Int) {
        panelRow = row
        panelExpanded = row
        panelOption = currentOptionIndex(row)
    }

    private func panelOptionCount(_ row: Int) -> Int {
        switch row {
        case 0: return 6
        case 1: return max(model.qualities.count, 1)
        default: return max(model.pages.count, 1)
        }
    }

    private func currentOptionIndex(_ row: Int) -> Int {
        switch row {
        case 0:
            let steps: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
            return steps.firstIndex { abs($0 - model.rate) < 0.01 } ?? 2
        case 1:
            return model.qualities.firstIndex { $0.name == model.currentQualityName } ?? 0
        default:
            return model.pageIndex
        }
    }

    private func panelOptionLabel(_ row: Int, _ option: Int) -> String {
        switch row {
        case 0:
            let steps: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
            return steps.indices.contains(option) ? "\(trimRate(steps[option]))×" : ""
        case 1:
            return model.qualities.indices.contains(option) ? model.qualities[option].name : ""
        default:
            return model.pages.indices.contains(option) ? "P\(option + 1) · \(model.pages[option].part)" : ""
        }
    }

    private func applyPanelOption(_ row: Int, _ option: Int) {
        switch row {
        case 0:
            let steps: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
            if steps.indices.contains(option) { model.setRate(steps[option]) }
        case 1:
            if model.qualities.indices.contains(option) {
                Task { await model.setQuality(model.qualities[option].id) }
            }
        default:
            if model.pages.indices.contains(option), option != model.pageIndex {
                Task { await model.switchPage(option) }
            }
        }
    }

    private var panelRowCount: Int { model.pages.count > 1 ? 7 : 6 }

    private func panelUp() {
        if panelRow > 0 { panelRow -= 1 }
        else { panelOpen = false; blog("panel close (up)") }
    }

    private func panelAdjust(_ dir: Int) {
        switch panelRow {
        case 0:
            let steps: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
            let current = steps.firstIndex { abs($0 - model.rate) < 0.01 } ?? 2
            let next = min(max(current + dir, 0), steps.count - 1)
            model.setRate(steps[next])
        case 1:
            guard model.qualities.count > 1 else { return }
            let idx = model.qualities.firstIndex { $0.name == model.currentQualityName } ?? 0
            let next = (idx + dir + model.qualities.count) % model.qualities.count
            Task { await model.setQuality(model.qualities[next].id) }
        case 2:
            model.danmakuOn.toggle()
            UserDefaults.standard.set(model.danmakuOn, forKey: "danmakuOn")
            blog("panel danmaku on=\(model.danmakuOn)")
        case 3:
            model.danmakuOpacityIdx = min(max(model.danmakuOpacityIdx + dir, 0), 3)
            UserDefaults.standard.set(model.danmakuOpacityIdx, forKey: "danmakuOpacityIdx")
            blog("panel danmaku opacity idx=\(model.danmakuOpacityIdx)")
        case 4:
            model.danmakuDensityIdx = min(max(model.danmakuDensityIdx + dir, 0), 2)
            UserDefaults.standard.set(model.danmakuDensityIdx, forKey: "danmakuDensityIdx")
            blog("panel danmaku density idx=\(model.danmakuDensityIdx)")
        case 5:
            model.danmakuAreaIdx = min(max(model.danmakuAreaIdx + dir, 0), 2)
            UserDefaults.standard.set(model.danmakuAreaIdx, forKey: "danmakuAreaIdx")
            blog("panel danmaku area idx=\(model.danmakuAreaIdx)")
        default:
            let count = model.pages.count
            guard count > 1 else { return }
            let next = (model.pageIndex + dir + count) % count
            Task { await model.switchPage(next) }
        }
    }
}

private struct AVPlayerViewRepresentable: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player { nsView.player = player }
    }
}

@MainActor
final class PlayerModel: ObservableObject {
    @Published var player: AVPlayer?
    @Published var error: String?
    @Published var danmaku: [Danmaku] = []
    @Published var danmakuOn: Bool = UserDefaults.standard.object(forKey: "danmakuOn") as? Bool ?? true
    @Published var danmakuOpacityIdx: Int = UserDefaults.standard.integer(forKey: "danmakuOpacityIdx")
    @Published var danmakuDensityIdx: Int = UserDefaults.standard.integer(forKey: "danmakuDensityIdx")
    @Published var danmakuAreaIdx: Int = UserDefaults.standard.integer(forKey: "danmakuAreaIdx")
    static let danmakuOpacitySteps: [Double] = [1.0, 0.8, 0.6, 0.4]
    static let danmakuDensityNames = ["全部", "适中", "精简"]
    static let danmakuAreaNames = ["全屏", "上半屏", "顶部"]
    var danmakuOpacity: Double { Self.danmakuOpacitySteps[min(max(danmakuOpacityIdx, 0), 3)] }
    var danmakuAreaFraction: Double { [1.0, 0.5, 0.28][min(max(danmakuAreaIdx, 0), 2)] }
    var filteredDanmaku: [Danmaku] {
        switch danmakuDensityIdx {
        case 1: return danmaku.enumerated().filter { $0.offset % 2 == 0 }.map { $0.element }
        case 2: return danmaku.enumerated().filter { $0.offset % 3 == 0 }.map { $0.element }
        default: return danmaku
        }
    }
    @Published var danmakuScale: Double = 1
    @Published var qualities: [(id: Int, name: String)] = []
    @Published var currentQualityName = "自动"
    @Published var pageIndex = 0
    @Published var nowSec: Double = 0
    @Published var durSec: Double = 0
    @Published var bufSec: Double = 0

    private(set) var pages: [VideoPage] = []
    private var item: VideoItem?
    private var manualQuality: Int?
    private var loader: DashResourceLoader?
    private var statusObservation: NSKeyValueObservation?
    private var reportTask: Task<Void, Never>?
    private var timeObserver: Any?

    func start(request: PlayRequest) async {
        NowPlayingClaim.shared.claim(title: request.item.title,
                                     toggle: { [weak self] in self?.togglePlayPause() })
        item = request.item
        pages = request.pages
        await load(pageIndex: request.pageIndex, startAt: nil)
    }

    func switchPage(_ index: Int) async {
        guard index != pageIndex, pages.indices.contains(index) else { return }
        await load(pageIndex: index, startAt: 0)
    }

    func setQuality(_ qn: Int) async {
        manualQuality = qn
        let now = player?.currentTime().seconds ?? 0
        await load(pageIndex: pageIndex, startAt: now)
    }

    @Published var isPlaying = false
    @Published var rate: Double = 1

    func togglePlayPause() {
        guard let player else { return }
        if player.rate > 0 {
            player.pause(); isPlaying = false
            NowPlayingClaim.shared.setPlaying(false)
            blog("toggle -> paused")
        } else {
            player.rate = Float(rate); isPlaying = true
            NowPlayingClaim.shared.setPlaying(true)
            blog("toggle -> playing")
        }
    }

    func play() { if let player { player.rate = Float(rate); isPlaying = true; NowPlayingClaim.shared.setPlaying(true) } }
    func pause() { player?.pause(); isPlaying = false; NowPlayingClaim.shared.setPlaying(false) }

    /// Playback speed; resuming from pause honors it.
    /// The global default speed (Settings page), read
    /// fresh for every video until the viewer picks a
    /// speed in this session's panel.
    static func defaultRate() -> Double {
        let steps: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
        let idx = UserDefaults.standard.integer(forKey: "defaultSpeedIdx")
        return steps[min(max(idx, 0), steps.count - 1)]
    }

    private var speedTouched = false

    func setRate(_ r: Double) {
        speedTouched = true
        rate = r
        if let player, player.timeControlStatus == .playing { player.rate = Float(r) }
        blog("player rate \(r)")
    }

    func cycleRate() {
        let steps: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
        setRate(steps.first { $0 > rate + 0.001 } ?? steps[0])
    }

    func cycleQuality() {
        guard qualities.count > 1 else { return }
        let idx = qualities.firstIndex { $0.name == currentQualityName } ?? 0
        let next = qualities[(idx + 1) % qualities.count]
        Task { await setQuality(next.id) }
    }

    /// Remote left/right in the player: 10-second skips, AVKit style.
    func seekBy(_ delta: Double) {
        guard let player else { return }
        let now = player.currentTime().seconds
        guard now.isFinite else { return }
        let target = max(0, now + delta)
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        let wasPlaying = player.timeControlStatus == .playing
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            guard let self, wasPlaying else { return }
            Task { @MainActor in
                if self.player?.timeControlStatus != .playing {
                    blog("seek resume fired")
                    self.player?.rate = Float(self.rate)
                }
            }
        }
        blog("player seek \(Int(now)) -> \(Int(target))")
    }

    /// Absolute seek (mouse clicks on the timeline).
    func seekAbsolute(_ seconds: Double) {
        guard let player else { return }
        let now = player.currentTime().seconds
        guard now.isFinite else { return }
        seekBy(seconds - now)
    }

    /// Volume steps from the panel.
    func adjustVolume(_ delta: Float) {
        guard let player else { return }
        player.volume = min(1, max(0, player.volume + delta))
        blog("player volume \(String(format: "%.1f", player.volume))")
    }

    private func load(pageIndex: Int, startAt: Double?) async {
        guard let item, pages.indices.contains(pageIndex) else { return }
        self.pageIndex = pageIndex
        if !speedTouched { rate = Self.defaultRate() }
        let page = pages[pageIndex]
        reportTask?.cancel()
        do {
            let info: PlayInfo
            if let warm = await WarmCache.shared.playInfo(bvid: item.bvid, cid: page.cid) {
                info = warm
                blog("playinfo warm hit \(item.bvid)")
            } else {
                info = try await API.playInfo(bvid: item.bvid, cid: page.cid)
            }
            qualities = info.qualities
            let preferences = StreamPreferences(
                preferredCodec: 12,
                supportedCodecs: [7, 12],
                allowHDR: AVPlayer.eligibleForHDRPlayback,
                allowDolbyVision: false,
                manualQuality: manualQuality
            )
            let headers = ["AVURLAssetHTTPHeaderFieldsKey": BiliClient.mediaHeaders]
            let playerItem: AVPlayerItem
            if info.hasDash, let selection = StreamSelector.select(info, preferences) {
                let newLoader = DashResourceLoader(selection: selection, policy: CDNPolicy(), fastLoad: true)
                let asset = AVURLAsset(url: DashResourceLoader.masterURL, options: headers)
                asset.resourceLoader.setDelegate(newLoader, queue: newLoader.queue)
                await newLoader.session.prepare()
                loader = newLoader
                playerItem = AVPlayerItem(asset: asset)
                if let v = selection.videos.first {
                    currentQualityName = info.qualities.first(where: { $0.id == v.id })?.name ?? "qn\(v.id)"
                    blog("play \(item.bvid) p\(page.page) qn=\(v.id) codecs=\(v.codecs) \(v.width)x\(v.height) fps=\(v.frameRate) HDR=\(v.isHDR)")
                }
            } else {
                blog("dash unavailable bvid=\(item.bvid) hasDash=\(info.hasDash) videos=\(info.videos.count) audios=\(info.audios.count)")
                let stream: ProgressiveStream
                do {
                    stream = try await API.progressiveStream(bvid: item.bvid, cid: page.cid)
                } catch {
                    blog("progressive html5 failed, retrying default platform: \(error)")
                    stream = try await API.progressiveStreamDefaultPlatform(bvid: item.bvid, cid: page.cid)
                }
                currentQualityName = stream.qualityName
                if stream.segments.count > 1 {
                    let composition = AVMutableComposition()
                    let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                    let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                    var cursor = CMTime.zero
                    for segmentURL in stream.segments {
                        let asset = AVURLAsset(url: segmentURL, options: headers)
                        let segDuration = try await asset.load(.duration)
                        guard CMTimeCompare(segDuration, .zero) > 0 else { continue }
                        let range = CMTimeRange(start: .zero, duration: segDuration)
                        if let src = try await asset.loadTracks(withMediaType: .video).first {
                            try compVideo?.insertTimeRange(range, of: src, at: cursor)
                        }
                        if let src = try await asset.loadTracks(withMediaType: .audio).first {
                            try compAudio?.insertTimeRange(range, of: src, at: cursor)
                        }
                        cursor = CMTimeAdd(cursor, segDuration)
                    }
                    playerItem = AVPlayerItem(asset: composition)
                    blog("play \(item.bvid) p\(page.page) progressive \(stream.qualityName) segments=\(stream.segments.count) stitched")
                } else {
                    playerItem = AVPlayerItem(asset: AVURLAsset(url: stream.url, options: headers))
                    blog("play \(item.bvid) p\(page.page) progressive \(stream.qualityName)")
                }
            }
            // Resume: explicit start wins; otherwise the server's last-play position for this part.
            var start = startAt ?? 0
            if startAt == nil, info.lastPlayCID == page.cid, info.lastPlayTime > 5,
               info.duration <= 0 || info.lastPlayTime < info.duration - 10 {
                start = info.lastPlayTime
                blog("resume at \(Int(start))s")
            }
            if startAt == nil, start <= 0 {
                // The server's record needs the account's
                // history switch on; the local record does
                // not, and the user keeps history off.
                let local = ResumeStore.get("\(item.bvid)|\(page.cid)")
                if local > 5, info.duration <= 0 || local < Double(info.duration) - 10 {
                    start = local
                    blog("resume local at \(Int(start))s")
                }
            }
            if player == nil { player = AVPlayer() }
            guard let player else { return }
            player.replaceCurrentItem(with: playerItem)
            statusObservation = playerItem.observe(\.status) { item, _ in
                if item.status == .failed {
                    blog("playerItem failed: \(String(describing: item.error))")
                }
            }
            installTimeObserver()
            if start > 0 {
                await player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                                  toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                                  toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600))
            }
            player.rate = Float(rate)
            isPlaying = true
            danmaku = await Self.loadDanmaku(cid: page.cid, duration: Double(info.duration))
            blog("danmaku loaded \(danmaku.count) for cid \(page.cid)")
            startReporting()
        } catch {
            blog("play failed: \(error)")
            self.error = "取流失败：\(error.localizedDescription)"
        }
    }

    /// Danmaku via the WBI segmented feed (DanmuTV's
    /// primary path). The whole-video XML is only a
    /// fallback: its raw-deflate payload fails to inflate
    /// whenever URLSession does not do it for us, which
    /// silently produced "loaded 0" on videos that do
    /// have danmaku (verified: cid 44015617588 holds
    /// 1,128 entries server-side, the XML path got 0).
    private static func loadDanmaku(cid: Int, duration: Double) async -> [Danmaku] {
        let known = duration > 0
        let segmentCount = known ? min(60, max(1, Int(ceil(duration / 360.0)))) : 60
        var all: [Danmaku] = []
        var index = 1
        while index <= segmentCount {
            let batch = Array(index...min(index + 3, segmentCount))
            var byIndex: [Int: [Danmaku]] = [:]
            await withTaskGroup(of: (Int, [Danmaku]).self) { group in
                for i in batch {
                    group.addTask { (i, (try? await API.danmakuSegment(cid: cid, segment: i)) ?? []) }
                }
                for await (i, items) in group { byIndex[i] = items }
            }
            let batchHad = batch.contains { !(byIndex[$0] ?? []).isEmpty }
            for i in batch { all.append(contentsOf: byIndex[i] ?? []) }
            index += 4
            if !known, !batchHad { break }
        }
        if all.isEmpty {
            all = (try? await API.danmakuXML(cid: cid)) ?? []
        }
        return all.sorted { $0.time < $1.time }
    }

    /// Publishes the playhead, duration and buffered end for the
    /// timeline chrome, twice a second.
    private func installTimeObserver() {
        guard let player else { return }
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            guard let self, let player = self.player, let current = player.currentItem else { return }
            let now = player.currentTime().seconds
            if now.isFinite { self.nowSec = now }
            let dur = current.duration.seconds
            if dur.isFinite, dur > 0 { self.durSec = dur }
            if let range = current.loadedTimeRanges.last?.timeRangeValue {
                let end = (range.start + range.duration).seconds
                if end.isFinite { self.bufSec = end }
            }
        }
    }

    private func startReporting() {
        reportTask?.cancel()
        guard let item, !pages.isEmpty else { return }
        let aid = item.aid
        let cid = pages[pageIndex].cid
        reportTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, let player = self.player else { return }
                let seconds = Int(player.currentTime().seconds)
                if seconds > 0 {
                    try? await API.reportProgress(aid: aid, cid: cid, seconds: seconds)
                    if let it = self.item {
                        if self.durSec > 0, Double(seconds) >= self.durSec - 10 {
                            ResumeStore.clear("\(it.bvid)|\(cid)")
                        } else {
                            ResumeStore.setSnapshot(id: "\(it.bvid)|\(cid)", seconds: Double(seconds),
                                                    duration: self.durSec, item: it)
                        }
                    }
                }
            }
        }
    }

    func stop() {
        NowPlayingClaim.shared.release()
        if let item, !pages.isEmpty, let player {
            let seconds = Int(player.currentTime().seconds)
            if seconds > 0 {
                let aid = item.aid, cid = pages[pageIndex].cid
                Task { try? await API.reportProgress(aid: aid, cid: cid, seconds: seconds) }
                if durSec > 0, Double(seconds) >= durSec - 10 {
                    ResumeStore.clear("\(item.bvid)|\(cid)")
                } else {
                    ResumeStore.setSnapshot(id: "\(item.bvid)|\(cid)", seconds: Double(seconds),
                                            duration: durSec, item: item)
                }
            }
        }
        reportTask?.cancel()
        if let timeObserver, let player { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause()
        statusObservation = nil
        loader = nil
        player = nil
    }
}

/// "1" for whole rates, "1.25" otherwise — for speed labels.
private func trimRate(_ r: Double) -> String {
    r == r.rounded() ? String(Int(r)) : String(r)
}
