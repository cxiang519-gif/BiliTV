//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import Foundation
import AppKit
import BiliKit

/// Owns the signed-in Bilibili account: restore from disk, QR login, persistence.
/// Storage: ~/Library/Application Support/BiliTV/account.json
/// First run imports the phase-0 player's account file so no rescan is needed.
@MainActor
final class AccountStore: ObservableObject {
    enum State {
        case loading
        case signedOut
        case signedIn(name: String)
    }

    @Published var state: State = .loading
    @Published var qrImage: NSImage?
    @Published var qrStatus = ""
    @Published var mid: Int = 0
    @Published var faceURL: String = ""

    private var qrTask: Task<Void, Never>?

    private var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/BiliTV")
    }
    private var accountFile: URL { supportDir.appendingPathComponent("account.json") }
    private var legacyAccountFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DashPlayerMac/account.json")
    }

    func bootstrap() async {
        if case .signedIn = state { return }
        if let account = loadAccount() {
            BiliClient.shared.setAccount(account)
            mid = account.mid
            do {
                // Current BiliKit's nav() already unwraps `data`.
                let nav = try await API.nav(as: account)
                let name = nav["uname"].string ?? "mid \(account.mid)"
                faceURL = nav["face"].string ?? ""
                blog("account restored mid=\(account.mid) name=\(name)")
                state = .signedIn(name: name)
                return
            } catch {
                blog("nav check failed, trusting saved account: \(error)")
                state = .signedIn(name: "mid \(account.mid)")
                return
            }
        }
        blog("no saved account, QR login required")
        state = .signedOut
    }

    private func loadAccount() -> Account? {
        let fm = FileManager.default
        var source = accountFile
        if !fm.fileExists(atPath: source.path), fm.fileExists(atPath: legacyAccountFile.path) {
            source = legacyAccountFile
            blog("importing phase-0 account file")
        }
        guard let data = try? Data(contentsOf: source),
              let account = try? JSONDecoder().decode(Account.self, from: data),
              !account.cookies["SESSDATA", default: ""].isEmpty else { return nil }
        if source == legacyAccountFile {
            try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
            try? data.write(to: accountFile)
        }
        return account
    }

    private func persist(_ account: Account) {
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(account) {
            try? data.write(to: accountFile)
        }
    }

    // MARK: - QR login

    func startQRLogin() {
        qrTask?.cancel()
        qrTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let (url, authCode) = try await API.tvQRCode()
                    self.qrImage = makeQRImage(url)
                    self.qrStatus = "请使用哔哩哔哩客户端扫码登录"
                    blog("QR code ready, polling")
                    let deadline = Date().addingTimeInterval(170)
                    var done = false
                    while !Task.isCancelled, Date() < deadline {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                        let result = try await API.tvQRPoll(authCode: authCode)
                        switch result {
                        case .waiting:
                            continue
                        case .scanned:
                            self.qrStatus = "已扫码，请在手机上确认登录"
                        case .expired:
                            blog("QR expired, regenerating")
                            done = true
                        case .success(let account):
                            self.persist(account)
                            BiliClient.shared.setAccount(account)
                            self.mid = account.mid
                            let nav = try? await API.nav(as: account)
                            let name = nav?["uname"].string ?? "mid \(account.mid)"
                            self.faceURL = nav?["face"].string ?? ""
                            blog("QR login success mid=\(account.mid) name=\(name)")
                            self.qrImage = nil
                            self.state = .signedIn(name: name)
                            return
                        }
                        if done { break }
                    }
                } catch {
                    if Task.isCancelled { return }
                    blog("QR login error: \(error)")
                    self.qrStatus = "网络异常，正在重试…"
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
        }
    }

    func cancelQRLogin() {
        qrTask?.cancel()
        qrTask = nil
    }
}
