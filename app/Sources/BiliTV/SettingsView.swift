//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import SwiftUI

/// Global settings page (sidebar, last row). Danmaku
/// defaults are the same UserDefaults keys both players
/// read, and the default speed is the rate every newly
/// opened video starts at until the viewer changes it in
/// the player panel — so one place sets them for the
/// whole app instead of per-video panels.
struct SettingsView: View {
    let isActive: Bool

    @AppStorage("danmakuOn") private var danmakuOn = true
    @AppStorage("liveDanmakuOn") private var liveDanmakuOn = true
    @AppStorage("danmakuOpacityIdx") private var opacityIdx = 0
    @AppStorage("danmakuDensityIdx") private var densityIdx = 0
    @AppStorage("danmakuAreaIdx") private var areaIdx = 0
    @AppStorage("defaultSpeedIdx") private var speedIdx = 2
    @State private var row = 0
    @State private var modalToken = 0
    @State private var dragAcc = 0.0
    @ObservedObject private var engine = FocusEngine.shared

    private let opacityNames = ["100%", "80%", "60%", "40%"]
    private let densityNames = ["全部", "适中", "精简"]
    private let areaNames = ["全屏", "上半屏", "顶部"]
    private let speedNames = ["0.5×", "0.75×", "1.0×", "1.25×", "1.5×", "2.0×"]
    private let rowCount = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 34) {
            Text("设置")
                .font(.system(size: 57, weight: .bold))
                .foregroundStyle(.white)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(0..<rowCount, id: \.self) { i in
                    rowView(i)
                }
            }
            Text("左右调整。对之后打开的视频和直播立即生效；播放中的面板里改的只管当前视频。")
                .font(.system(size: TV.caption))
                .foregroundStyle(TV.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, TV.pagePadding)
        .padding(.top, 54)
        .background(TV.background)
        .onAppear { if isActive { registerKeys() } }
        .onChange(of: isActive) { _, active in
            if active { registerKeys() } else { releaseKeys() }
        }
        .onChange(of: engine.sidebarOpen) { _, open in
            if open { releaseKeys() } else if isActive { registerKeys() }
        }
        .onDisappear { releaseKeys() }
    }

    private func rowView(_ i: Int) -> some View {
        let focused = row == i
        return HStack(spacing: 18) {
            Text(title(i))
                .font(.system(size: 31, weight: .medium))
            Spacer()
            Text("‹")
                .font(.system(size: 31, weight: .semibold))
                .opacity(focused ? 0.55 : 0)
            Text(valueText(i))
                .font(.system(size: 31, weight: .semibold))
                .frame(minWidth: 120)
            Text("›")
                .font(.system(size: 31, weight: .semibold))
                .opacity(focused ? 0.55 : 0)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .frame(width: 860, alignment: .leading)
        .background(focused ? Color.white : Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .foregroundStyle(focused ? Color.black : Color.white)
    }

    private func title(_ i: Int) -> String {
        switch i {
        case 0: return "点播弹幕"
        case 1: return "直播弹幕"
        case 2: return "弹幕透明度"
        case 3: return "弹幕密度"
        case 4: return "弹幕显示区域"
        default: return "默认倍速"
        }
    }

    private func valueText(_ i: Int) -> String {
        switch i {
        case 0: return danmakuOn ? "开" : "关"
        case 1: return liveDanmakuOn ? "开" : "关"
        case 2: return opacityNames[min(max(opacityIdx, 0), opacityNames.count - 1)]
        case 3: return densityNames[min(max(densityIdx, 0), densityNames.count - 1)]
        case 4: return areaNames[min(max(areaIdx, 0), areaNames.count - 1)]
        default: return speedNames[min(max(speedIdx, 0), speedNames.count - 1)]
        }
    }

    private func adjust(_ dir: Int) {
        switch row {
        case 0: danmakuOn.toggle()
        case 1: liveDanmakuOn.toggle()
        case 2: opacityIdx = min(max(opacityIdx + dir, 0), opacityNames.count - 1)
        case 3: densityIdx = min(max(densityIdx + dir, 0), densityNames.count - 1)
        case 4: areaIdx = min(max(areaIdx + dir, 0), areaNames.count - 1)
        default: speedIdx = min(max(speedIdx + dir, 0), speedNames.count - 1)
        }
        blog("settings row=\(row) value=\(valueText(row))")
    }

    private func registerKeys() {
        modalToken = FocusEngine.shared.claimModal { code in
            switch code {
            case 126: row = max(row - 1, 0); return true
            case 125: row = min(row + 1, rowCount - 1); return true
            case 123: adjust(-1); return true
            case 124: adjust(1); return true
            case 36, 49: adjust(1); return true
            case 53, 64: engine.openSidebar(); return true
            default: return false
            }
        }
        // Horizontal drags adjust the focused row with
        // the player panel's stride (90 per step): the
        // shared stepper's 45-per-step made a single
        // swipe blow through a whole value range.
        FocusEngine.shared.scrubHandler = { dx in
            dragAcc += dx
            let stride = 90.0
            while abs(dragAcc) >= stride {
                let dir = dragAcc > 0 ? 1 : -1
                dragAcc -= Double(dir) * stride
                adjust(dir)
            }
            // Always consumed while this page is active:
            // returning false would let the shared
            // stepper turn the same drag into 45-per-step
            // key steps and change the value anyway.
            return true
        }
    }

    private func releaseKeys() {
        FocusEngine.shared.releaseModal(modalToken)
        FocusEngine.shared.scrubHandler = nil
        dragAcc = 0
    }
}
