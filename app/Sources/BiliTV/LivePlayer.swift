//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import SwiftUI
import AVKit
import BiliKit

/// Full-screen live player: BiliKit hands back an HLS stream,
/// AVPlayer plays it directly. The visible chrome is the
/// system's own AVPlayerView floating bar, same as the VOD
/// player. Remote: center toggles play, up/down adjust volume,
/// Back closes.
struct LivePlayerView: View {
    let room: LiveRoom
    let onClose: () -> Void
    @StateObject private var model = LivePlayerModel()
    @State private var modalToken = 0
    @State private var chromeVisible = true
    @State private var lastInteraction = Date()
    @State private var flashText: String?
    @State private var flashStamp = 0
    @State private var panelOpen = false
    @State private var panelExpanded = false
    @State private var panelOption = 0
    @State private var panelRow = 0
    @AppStorage("danmakuOpacityIdx") private var dmOpacityIdx = 0
    @AppStorage("danmakuDensityIdx") private var dmDensityIdx = 0
    @AppStorage("danmakuAreaIdx") private var dmAreaIdx = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            LivePlayerSurface(player: model.player)
                .ignoresSafeArea()
            if !model.statusText.isEmpty {
                Text(model.statusText)
                    .font(.system(size: TV.body))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if model.danmakuOn {
                LiveDanmakuView(items: model.liveDanmaku, player: model.player,
                                opacity: PlayerModel.danmakuOpacitySteps[min(max(dmOpacityIdx, 0), 3)],
                                areaFraction: [1.0, 0.5, 0.28][min(max(dmAreaIdx, 0), 2)])
                    .allowsHitTesting(false)
            }
            if let flashText {
                VStack {
                    Text(flashText)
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
            if chromeVisible, !panelOpen, model.statusText.isEmpty {
                VStack {
                    Spacer()
                    chrome
                }
                .transition(.opacity)
            }
            if panelOpen {
                panel
                    .transition(.opacity)
            }
        }
        .onContinuousHover { phase in
            if case .active = phase { poke() }
        }
        .onAppear {
            modalToken = FocusEngine.shared.claimModal { code in
                if panelOpen {
                    if panelExpanded {
                        switch code {
                        case 126, 123: panelOption = max(panelOption - 1, 0)
                        case 125, 124: panelOption = min(panelOption + 1, max(model.qualities.count - 1, 0))
                        case 36, 49:
                            if model.qualities.indices.contains(panelOption) {
                                let qn = model.qualities[panelOption].qn
                                Task { await model.setQuality(qn) }
                                blog("live panel quality applied qn=\(qn)")
                            }
                            panelExpanded = false
                        case 53: panelExpanded = false
                        default: break
                        }
                    } else {
                        switch code {
                        case 126: panelRow = max(panelRow - 1, 0)
                        case 125: panelRow = min(panelRow + 1, 4)
                        case 36, 49:
                            if panelRow == 0 {
                                expandLivePanel()
                            } else if panelRow == 1 {
                                model.setDanmakuOn(!model.danmakuOn)
                            } else {
                                adjustLiveDanmaku(panelRow, 1)
                            }
                        case 123: adjustLiveDanmaku(panelRow, -1)
                        case 124: adjustLiveDanmaku(panelRow, 1)
                        case 53: panelOpen = false; blog("live panel close")
                        default: break
                        }
                    }
                    poke()
                    return true
                }
                switch code {
                case 53: onClose(); return true
                case 36, 49: model.togglePlayPause(); poke(); return true
                case 126, 64: panelOpen = true; panelExpanded = false; panelRow = 0; blog("live panel open"); poke(); return true
                case 123, 124, 125: return true
                default: return false
                }
            }
        }
        .task {
            await model.start(room: room)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Date().timeIntervalSince(lastInteraction) > 4, model.isPlaying {
                    withAnimation { chromeVisible = false }
                }
            }
        }
        .onDisappear { FocusEngine.shared.releaseModal(modalToken); model.stop() }
    }

    /// Danmaku setting rows clamp at both ends, same as
    /// the VOD panel (no wrap-around cycling).
    private func adjustLiveDanmaku(_ row: Int, _ dir: Int) {
        switch row {
        case 2: dmOpacityIdx = min(max(dmOpacityIdx + dir, 0), 3)
        case 3: dmDensityIdx = min(max(dmDensityIdx + dir, 0), 2)
        case 4: dmAreaIdx = min(max(dmAreaIdx + dir, 0), 2)
        default: break
        }
    }

    private func poke() {
        lastInteraction = Date()
        if !chromeVisible {
            withAnimation { chromeVisible = true }
        }
    }

    private var chrome: some View {
        HStack(spacing: 16) {
            Text("LIVE")
                .font(.system(size: 23, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.92), in: Capsule())
            VStack(alignment: .leading, spacing: 3) {
                Text(room.title)
                    .font(.system(size: TV.caption, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(room.uname)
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
        .padding(.horizontal, TV.pagePadding)
        .padding(.top, 60)
        .padding(.bottom, 44)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.62)], startPoint: .top, endPoint: .bottom)
        )
    }

    private var panel: some View {
        HStack {
            Spacer()
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(room.title)
                        .font(.system(size: TV.cardTitle, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text("\(room.uname) · 当前清晰度 \(model.currentQualityName)")
                        .font(.system(size: TV.caption))
                        .foregroundStyle(TV.secondary)
                }
                if panelExpanded {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(0..<model.qualities.count, id: \.self) { option in
                            liveOptionView(option)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        liveRow(0, "清晰度", model.currentQualityName, chevron: true) { expandLivePanel() }
                        liveRow(1, "弹幕", model.danmakuOn ? "开" : "关", chevron: false) {
                            model.setDanmakuOn(!model.danmakuOn)
                        }
                        liveRow(2, "弹幕透明度", "\(Int(PlayerModel.danmakuOpacitySteps[min(max(dmOpacityIdx, 0), 3)] * 100))%", chevron: false) {
                            adjustLiveDanmaku(2, 1)
                        }
                        liveRow(3, "弹幕密度", PlayerModel.danmakuDensityNames[min(max(dmDensityIdx, 0), 2)], chevron: false) {
                            adjustLiveDanmaku(3, 1)
                        }
                        liveRow(4, "显示区域", PlayerModel.danmakuAreaNames[min(max(dmAreaIdx, 0), 2)], chevron: false) {
                            adjustLiveDanmaku(4, 1)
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

    private func liveRow(_ row: Int, _ title: String, _ value: String, chevron: Bool, action: @escaping () -> Void) -> some View {
        let focused = panelRow == row
        return Button(action: action) {
            HStack(spacing: 14) {
                Text(title)
                    .font(.system(size: TV.body, weight: .medium))
                Spacer()
                Text(value)
                    .font(.system(size: TV.body))
                    .foregroundStyle(focused ? Color.black.opacity(0.55) : TV.secondary)
                if chevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(focused ? Color.black.opacity(0.55) : TV.secondary)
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

    private func expandLivePanel() {
        guard !model.qualities.isEmpty else { return }
        panelExpanded = true
        panelOption = model.qualities.firstIndex { $0.qn == model.currentQN } ?? 0
        blog("live panel expand quality")
    }

    private func liveOptionView(_ option: Int) -> some View {
        let quality = model.qualities[option]
        let focused = panelOption == option
        return Button {
            Task { await model.setQuality(quality.qn) }
            panelExpanded = false
        } label: {
            HStack(spacing: 12) {
                Text(quality.name)
                    .font(.system(size: TV.body, weight: focused ? .semibold : .regular))
                Spacer()
                if quality.qn == model.currentQN {
                    Image(systemName: "checkmark")
                        .font(.system(size: 20, weight: .semibold))
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(focused ? Color.white : Color.white.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(focused ? .black : .white)
        }
        .buttonStyle(.plain)
    }

    private func flash(_ text: String) {
        flashText = text
        flashStamp += 1
        let stamp = flashStamp
        Task {
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            if flashStamp == stamp { flashText = nil }
        }
    }
}

@MainActor
final class LivePlayerModel: ObservableObject {
    let player = AVPlayer()
    @Published var statusText = "正在连接直播…"
    @Published var isPlaying = false
    @Published var qualities: [(qn: Int, name: String)] = []
    @Published var currentQN = 10000
    @Published var danmakuOn = UserDefaults.standard.object(forKey: "liveDanmakuOn") as? Bool ?? true
    @Published var liveDanmaku: [Danmaku] = []
    private let danmakuClient = LiveDanmakuClient()
    private var danmakuSeq: Int64 = 0

    var currentQualityName: String {
        qualities.first { $0.qn == currentQN }?.name ?? "\(currentQN)"
    }

    private var roomID = 0

    func start(room: LiveRoom) async {
        roomID = room.roomID
        do {
            let info = try await API.livePlayInfo(roomID: room.roomID)
            guard info.isLive,
                  let stream = info.preferredStream(useVLC: false, allowHEVC: true),
                  let urlString = stream.urls.first,
                  let url = URL(string: urlString) else {
                statusText = "这个直播间暂时没有可播放的流"
                blog("live play failed room=\(room.roomID) no-hls-stream isLive=\(info.isLive)")
                return
            }
            currentQN = info.currentQuality
            let menu = info.qualities
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": BiliClient.mediaHeaders])
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            player.play()
            NowPlayingClaim.shared.claim(title: room.title,
                                         toggle: { [weak self] in self?.togglePlayPause() })
            isPlaying = true
            statusText = ""
            blog("live play room=\(room.roomID) uname=\(room.uname) qn=\(info.currentQuality) codec=\(stream.codec) format=\(stream.format)")
            Task { await verifyQualities(menu: menu) }
            if danmakuOn { startDanmaku(roomID: room.roomID) }
        } catch {
            statusText = "直播加载失败"
            blog("live play failed room=\(room.roomID): \(error)")
        }
    }

    func togglePlayPause() {
        if player.timeControlStatus == .playing {
            player.pause(); isPlaying = false
            NowPlayingClaim.shared.setPlaying(false)
            blog("live toggle -> paused")
        } else {
            player.play(); isPlaying = true
            NowPlayingClaim.shared.setPlaying(true)
            blog("live toggle -> playing")
        }
    }

    /// Quality switch from the settings panel. Volume is not
    /// handled here at all: the phone remote's hardware volume
    /// buttons drive the Mac's system volume through the bridge.
    func setQuality(_ qn: Int) async {
        guard qn != currentQN, roomID > 0 else { return }
        do {
            let info = try await API.livePlayInfo(roomID: roomID, quality: qn)
            guard info.isLive,
                  let stream = info.preferredStream(useVLC: false, allowHEVC: true),
                  let urlString = stream.urls.first,
                  let url = URL(string: urlString) else {
                blog("live quality switch failed room=\(roomID) qn=\(qn) no-stream")
                return
            }
            let wasPlaying = isPlaying
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": BiliClient.mediaHeaders])
            player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
            if wasPlaying { player.play() }
            currentQN = info.currentQuality
            blog("live quality -> \(info.currentQuality)")
        } catch {
            blog("live quality switch failed room=\(roomID): \(error)")
        }
    }

    /// The advertised menu is the platform catalog: several
    /// entries return the same actual stream (verified live on
    /// 2026-12-02: Dolby/4K/2K all returned the source stream,
    /// and the two lowest labels returned a higher one). Keep
    /// only entries whose request returns that very quality,
    /// so the panel never offers a label the room doesn't have.
    private func verifyQualities(menu: [(qn: Int, name: String)]) async {
        var real: [(qn: Int, name: String)] = []
        for entry in menu {
            if entry.qn == currentQN {
                real.append(entry)
            } else if let info = try? await API.livePlayInfo(roomID: roomID, quality: entry.qn),
                      info.currentQuality == entry.qn {
                real.append(entry)
            }
        }
        qualities = real.isEmpty ? menu.filter { $0.qn == currentQN } : real
        blog("live qualities verified room=\(roomID) real=\(qualities.map { $0.qn })")
    }

    private func startDanmaku(roomID: Int) {
        danmakuClient.onEvent = { [weak self] event in
            Task { @MainActor [weak self] in
                guard let self, self.danmakuOn else { return }
                let now = self.player.currentTime().seconds
                guard now.isFinite else { return }
                self.danmakuSeq += 1
                let densityIdx = UserDefaults.standard.integer(forKey: "danmakuDensityIdx")
                if densityIdx == 1, self.danmakuSeq % 2 == 0 { return }
                if densityIdx == 2, self.danmakuSeq % 3 != 0 { return }
                if self.liveDanmaku.count > 600 { self.liveDanmaku.removeFirst(300) }
                self.liveDanmaku.append(Danmaku(id: self.danmakuSeq, time: now + 0.05, mode: event.mode,
                                                 fontSize: event.fontSize, color: event.color,
                                                 text: event.text, weight: 5))
            }
        }
        danmakuClient.start(roomID: roomID)
    }

    func setDanmakuOn(_ on: Bool) {
        danmakuOn = on
        UserDefaults.standard.set(on, forKey: "liveDanmakuOn")
        if on {
            startDanmaku(roomID: roomID)
        } else {
            danmakuClient.stop()
            liveDanmaku = []
        }
        blog("live danmaku on=\(on)")
    }

    func stop() {
        danmakuClient.stop()
        NowPlayingClaim.shared.release()
        player.pause()
        player.replaceCurrentItem(with: nil)
        if roomID > 0 { blog("live stop room=\(roomID)") }
    }
}

private struct LivePlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player { nsView.player = player }
    }
}
