//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import Foundation
import AppKit
import ApplicationServices

/// The atv-core bridge, integrated. The mature Companion-protocol
/// implementation (atv-cli, bundled in Contents/Helpers — not rewritten)
/// runs as a child of BiliTV: starts with the app, dies with the app,
/// no separate menu-bar program. The iPhone's built-in Remote pairs to
/// it exactly as before; pairing state lives in ~/.config/atv and is
/// untouched by the move.
final class BridgeManager: ObservableObject {
    static let shared = BridgeManager()

    enum State { case stopped, starting, ready }
    @Published private(set) var state: State = .stopped

    private var process: Process?
    private var restarts = 0
    private var stopping = false
    private var observerInstalled = false

    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    private static var helperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/atv-cli")
    }

    func start() {
        guard process == nil else { return }
        let helper = Self.helperURL
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            blog("bridge helper missing in bundle")
            return
        }
        blog("bridge ax trusted=\(AXIsProcessTrusted())")
        if !AXIsProcessTrusted() { requestAccessibilityTrust() }
        if !observerInstalled {
            observerInstalled = true
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
                self?.stop()
            }
        }
        sweepOrphans()
        sweepDnsSdOrphans()
        launch(helper)
    }

    /// A previous BiliTV that was killed (not quit) leaves its bridge
    /// behind as an orphan; two bridges advertising the same name is
    /// what put the "(2)" suffix on the phone. Sweep before starting.
    private func sweepOrphans() {
        let list = Process()
        list.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        list.arguments = ["-f", "BiliTV.app/Contents/Helpers/atv-cli"]
        let pipe = Pipe()
        list.standardOutput = pipe
        guard (try? list.run()) != nil else { return }
        list.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in text.split(separator: "\n") {
            guard let pid = Int32(line) else { continue }
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-o", "ppid=", "-p", "\(pid)"]
            let psPipe = Pipe()
            ps.standardOutput = psPipe
            guard (try? ps.run()) != nil else { continue }
            ps.waitUntilExit()
            let ppidText = String(data: psPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if Int32(ppidText) == 1 {
                kill(pid, SIGTERM)
                blog("bridge orphan swept pid=\(pid)")
            }
        }
    }

    private func setState(_ newState: State) {
        if Thread.isMainThread { state = newState }
        else { DispatchQueue.main.async { self.state = newState } }
    }

    /// The bridge streams raw remote-drag deltas on its
    /// stdout as "[touchstream] dx dy" lines. Chunks may
    /// split a line anywhere, so keep the partial tail.
    private var streamBuffer = ""

    private func consumeTouchStream(_ chunk: String) {
        streamBuffer += chunk
        let lines = streamBuffer.components(separatedBy: "\n")
        streamBuffer = lines.last ?? ""
        for line in lines.dropLast() {
            guard let range = line.range(of: "[touchstream] ") else { continue }
            let parts = line[range.upperBound...].split(separator: " ")
            guard parts.count >= 2, let dx = Double(parts[0]), let dy = Double(parts[1]) else { continue }
            DispatchQueue.main.async {
                if !NSApp.isActive {
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.windows.first?.makeKeyAndOrderFront(nil)
                }
                KeyRouter.shared.handleScroll(dx: dx, dy: dy)
            }
        }
    }

    private func launch(_ helper: URL) {
        let proc = Process()
        proc.executableURL = helper
        proc.arguments = ["--target", "mac", "--pin", "1111", "--no-prompt", "--no-ui", "--name", "BiliTV"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            bridgeLog(text)
            if text.contains("atv-cli ready") {
                self?.setState(.ready)
            }
            if text.contains("[touchstream]") {
                self?.consumeTouchStream(text)
            }
            if text.contains("button:") {
                // Any remote input pulls the app to the front, so
                // the user never has to reach for the mouse first
                // (the GameLauncher pull-back does the same).
                DispatchQueue.main.async {
                    if !NSApp.isActive {
                        NSApp.activate(ignoringOtherApps: true)
                        NSApp.windows.first?.makeKeyAndOrderFront(nil)
                        blog("bridge input -> app activated")
                    }
                }
            }
        }
        proc.terminationHandler = { [weak self] finished in
            guard let self else { return }
            DispatchQueue.main.async {
                if self.process === finished { self.process = nil }
                self.setState(.stopped)
                blog("bridge exited status=\(finished.terminationStatus)")
                if !self.stopping, self.restarts < 3 {
                    self.restarts += 1
                    blog("bridge restarting (\(self.restarts))")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        if self.process == nil { self.launch(Self.helperURL) }
                    }
                }
            }
        }
        do {
            try proc.run()
            process = proc
            setState(.starting)
            blog("bridge started pid=\(proc.processIdentifier)")
        } catch {
            blog("bridge start failed: \(error)")
        }
    }

    func stop() {
        stopping = true
        if let pid = process?.processIdentifier { killBridgeChildren(pid) }
        process?.terminate()
        process = nil
        setState(.stopped)
    }

    /// The bridge registers with mDNS by spawning dns-sd
    /// subprocesses and never reaps them: on exit they
    /// reparent to launchd and keep advertising forever.
    /// Dozens of those stale registrations were the real
    /// cause of the phone's "(2)" device name and its
    /// erroring first connects. Kill the children first.
    private func killBridgeChildren(_ pid: Int32) {
        let list = Process()
        list.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        list.arguments = ["-P", "\(pid)"]
        let pipe = Pipe()
        list.standardOutput = pipe
        guard (try? list.run()) != nil else { return }
        list.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in text.split(separator: "\n") {
            guard let child = Int32(line) else { continue }
            kill(child, SIGTERM)
            blog("bridge child swept pid=\(child)")
        }
    }

    /// Orphaned dns-sd registrars from bridges that died
    /// before this cleanup existed: parent is launchd and
    /// the registration carries our fake-Apple-TV markers.
    private func sweepDnsSdOrphans() {
        let list = Process()
        list.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        list.arguments = ["-f", "dns-sd -R"]
        let pipe = Pipe()
        list.standardOutput = pipe
        guard (try? list.run()) != nil else { return }
        list.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in text.split(separator: "\n") {
            guard let pid = Int32(line) else { continue }
            let ps = Process()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-o", "ppid=,command=", "-p", "\(pid)"]
            let psPipe = Pipe()
            ps.standardOutput = psPipe
            guard (try? ps.run()) != nil else { continue }
            ps.waitUntilExit()
            let out = String(data: psPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let ppid = Int32(out.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") ?? -1
            if ppid == 1, out.contains("rpMd=AppleTV") || out.contains("ModelName=Apple TV") || out.contains("model=AppleTV") {
                kill(pid, SIGTERM)
                blog("dns-sd orphan swept pid=\(pid)")
            }
        }
    }
}

/// Append bridge output to ~/Library/Logs/bilitv-bridge.log.
private func bridgeLog(_ text: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/bilitv-bridge.log")
    if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
    } else {
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// One-time system prompt for the Accessibility grant (the bridge's
/// key injection needs it, attributed to BiliTV as the parent app).
func requestAccessibilityTrust() {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(options)
}

// Key handling lives in FocusEngine.swift (KeyRouter + FocusEngine):
// the probe proved keys arrive, so the router now acts on them.
