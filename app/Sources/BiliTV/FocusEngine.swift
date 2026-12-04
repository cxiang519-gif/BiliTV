//
//  BiliTV — Mac 上的大屏 Bilibili 客户端
//  Copyright (C) 2026 BiliTV contributors
//  SPDX-License-Identifier: GPL-3.0-only
//

import SwiftUI
import AppKit

/// Manual focus engine for the home layer (tab bar, hero, poster rows).
///
/// Why this exists: arrow keys from the phone remote demonstrably
/// reached the app (key probe, 2026-12-02 19:02), but SwiftUI's own
/// focus engine never moved the selection in the stacked-pages
/// layout, and the unhandled keys beeped. So selection is computed
/// here from plain state, pages render highlights from it, and
/// handled keys are swallowed before the system can beep at them.
///
/// The model is rows of item ids: a poster wall is rows of four, a
/// shelf is a single row. Zones stack vertically: tab bar, hero
/// actions, then the rows. Each page registers its rows whenever it
/// becomes active or its content changes, and remembers its last
/// selection per page.
@MainActor
final class FocusEngine: ObservableObject {
    static let shared = FocusEngine()

    enum Zone { case hero, grid }

    @Published var zone: Zone = .grid
    @Published var selectedID: String?
    /// Which row of the current page holds the focus.
    /// Views must key highlighting and scrolling on
    /// (row, id): ids repeat across shelves.
    @Published private(set) var focusRow = 0
    @Published var heroIndex = 0

    /// The Apple-style sidebar: hidden until summoned, one cursor.
    @Published var sidebarOpen = false
    @Published var sidebarIndex = 0
    private var sidebarCount = 0
    private var onSidebarSelect: ((Int) -> Void)?

    /// True while a detail/player/live surface covers the home layer.
    var suspended = false
    /// First claim on keys while a modal surface is up; returns true
    /// when the key was consumed.
    var modalHandler: ((UInt16) -> Bool)?
    /// The video player's claim on horizontal drags (scrubbing).
    var scrubHandler: ((Double) -> Bool)?
    private var modalToken = 0

    /// Claim the modal key slot; returns a token. Release with the
    /// same token: a surface that disappears late can no longer wipe
    /// the handler of the surface that replaced it. (v0.11 bug: the
    /// detail page's onDisappear cleared the player's handler, and
    /// every remote key fell through to AVPlayerView.)
    func claimModal(_ handler: @escaping (UInt16) -> Bool) -> Int {
        modalToken += 1
        modalHandler = handler
        blog("modal claimed token=\(modalToken)")
        return modalToken
    }

    func releaseModal(_ token: Int) {
        if token == modalToken {
            modalHandler = nil
            blog("modal released token=\(token)")
        }
    }

    private var pageKey = ""
    private var rows: [[String]] = []
    private var heroCount = 0
    private var onGrid: ((String) -> Void)?
    private var onHero: ((Int) -> Void)?
    private var onHeroPage: ((Int) -> Void)?
    private var remembered: [String: String] = [:]

    // MARK: registration

    func registerSidebar(count: Int, onSelect: @escaping (Int) -> Void) {
        sidebarCount = count
        onSidebarSelect = onSelect
    }

    func noteSidebarSelected(_ index: Int) {
        sidebarIndex = index
    }

    func openSidebar() {
        guard !sidebarOpen else { return }
        sidebarOpen = true
        blog("sidebar open idx=\(sidebarIndex)")
    }

    func closeSidebar() {
        guard sidebarOpen else { return }
        sidebarOpen = false
        blog("sidebar close")
    }

    /// Called by the active page whenever it activates or its content
    /// or hero changes. Inactive pages must not call this.
    func syncPage(key: String, rows: [[String]], heroCount: Int,
                  onGrid: @escaping (String) -> Void,
                  onHero: @escaping (Int) -> Void,
                  onHeroPage: ((Int) -> Void)? = nil) {
        let flat = rows.flatMap { $0 }
        if key != pageKey {
            pageKey = key
            self.rows = rows
            self.heroCount = heroCount
            self.onGrid = onGrid
            self.onHero = onHero
            self.onHeroPage = onHeroPage
            if let saved = remembered[key], flat.contains(saved) {
                selectedID = saved
            } else {
                selectedID = flat.first
            }
            if heroIndex >= max(heroCount, 1) { heroIndex = 0 }
            zone = heroCount > 0 ? .hero : .grid
            rederivePosition()
            blog("focus page=\(key) items=\(flat.count) sel=\(selectedID ?? "nil")")
        } else {
            self.rows = rows
            self.heroCount = heroCount
            self.onGrid = onGrid
            self.onHero = onHero
            self.onHeroPage = onHeroPage
            if let sel = selectedID, !flat.contains(sel) {
                selectedID = flat.first
            } else if selectedID == nil {
                selectedID = flat.first
            }
            rederivePosition()
        }
    }

    // MARK: key handling

    /// Returns true when the key was consumed (swallowed, no beep).
    func handleKey(_ code: UInt16) -> Bool {
        if code == 64 {
            if sidebarOpen { closeSidebar() } else { openSidebar() }
            return true
        }
        if sidebarOpen {
            switch code {
            case 126: sidebarIndex = max(0, sidebarIndex - 1)
            case 125: sidebarIndex = min(max(sidebarCount - 1, 0), sidebarIndex + 1)
            case 36:
                let index = sidebarIndex
                sidebarOpen = false
                onSidebarSelect?(index)
            case 53, 124: sidebarOpen = false
            default: return false
            }
            logState()
            return true
        }
        switch code {
        case 123: move(-1, 0)
        case 124: move(1, 0)
        case 125: move(0, 1)
        case 126: move(0, -1)
        case 36: activate()
        case 53: openSidebar()
        default:
            return false
        }
        return true
    }

    private func locate(_ id: String) -> (row: Int, col: Int)? {
        for (r, row) in rows.enumerated() {
            if let c = row.firstIndex(of: id) { return (r, c) }
        }
        return nil
    }

    /// The focus position as state. Kept in step by
    /// move() and re-derived on page syncs — preferring
    /// the copy of the selection the viewer is actually
    /// on when an id appears in more than one row.
    private var curRow = 0
    private var curCol = 0

    private func rederivePosition() {
        guard let sel = selectedID else { curRow = 0; curCol = 0; focusRow = 0; return }
        if rows.indices.contains(curRow), rows[curRow].indices.contains(curCol),
           rows[curRow][curCol] == sel { focusRow = curRow; return }
        if let pos = locate(sel) { curRow = pos.row; curCol = pos.col; focusRow = curRow; return }
        curRow = 0; curCol = 0
        focusRow = 0
    }

    /// Everything the drag stepper needs to tell "the
    /// focus moved" from "it hit a wall" — position
    /// included, since moving between two copies of the
    /// same video changes the position but not the id.
    var stateSignature: String {
        "\(zone)|\(selectedID ?? "")|\(curRow)|\(curCol)|\(heroIndex)|\(sidebarIndex)|\(sidebarOpen)"
    }

    private func select(_ id: String) {
        selectedID = id
        remembered[pageKey] = id
        logState()
    }

    private func exitUp() {
        if heroCount > 0 { zone = .hero; logState() }
        else if KeyRouter.shared.isDraining {
            // A scroll drag that reaches the top row stops
            // there (the stepper reads the unchanged state
            // as a wall and drops the rest of the batch).
            // Flinging through into the sidebar was the
            // overshoot the user kept hitting; the sidebar
            // opens from a discrete up press, the option
            // key, or the mouse — never mid-drag.
        }
        else { openSidebar() }
    }

    private func move(_ dx: Int, _ dy: Int) {
        switch zone {
        case .hero:
            if dx != 0 {
                if let pager = onHeroPage {
                    pager(dx)
                } else {
                    heroIndex = min(max(heroIndex + dx, 0), max(heroCount - 1, 0))
                }
                logState()
            }
            if dy > 0 { zone = .grid; logState() }
            if dy < 0 { openSidebar() }
        case .grid:
            guard selectedID != nil, rows.indices.contains(curRow),
                  rows[curRow].indices.contains(curCol) else {
                if dy < 0 { exitUp() }
                return
            }
            let pos = (row: curRow, col: curCol)
            if dx != 0 {
                if dx < 0, pos.col == 0 { openSidebar(); return }
                let row = rows[pos.row]
                let target = min(max(pos.col + dx, 0), row.count - 1)
                if target != pos.col { curCol = target; select(row[target]) }
            }
            if dy > 0, pos.row + 1 < rows.count {
                let row = rows[pos.row + 1]
                curRow = pos.row + 1
                curCol = min(pos.col, row.count - 1)
                select(row[curCol])
            }
            if dy < 0 {
                if pos.row > 0 {
                    let row = rows[pos.row - 1]
                    curRow = pos.row - 1
                    curCol = min(pos.col, row.count - 1)
                    select(row[curCol])
                } else {
                    exitUp()
                }
            }
            focusRow = curRow
        }
    }

    private func activate() {
        switch zone {
        case .hero:
            onHero?(heroIndex)
        case .grid:
            if let sel = selectedID { onGrid?(sel) }
        }
        logState()
    }

    private func logState() {
        blog("focus zone=\(zone) sel=\(selectedID ?? "nil") hero=\(heroIndex) side=\(sidebarIndex)")
    }
}

/// Routes hardware key events before SwiftUI's responder chain sees
/// them. With the forked bridge (2026-12-02), the remote's power
/// button arrives as F13 and quits the app; the TV (Home) button
/// toggles full screen. Modal surfaces get first claim; then the
/// home focus engine. Handled keys are swallowed: no more system
/// beeps for eaten arrows.
final class KeyRouter {
    static let shared = KeyRouter()
    private var monitor: Any?

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            blog("keyprobe code=\(code)")
            if code == 105 {
                blog("power key -> quit app")
                NSApp.terminate(nil)
                return nil
            }
            if code == 115 {
                blog("home key -> fullscreen toggle")
                NSApp.keyWindow?.toggleFullScreen(nil)
                return nil
            }
            if [123, 124, 125, 126, 36, 49, 53].contains(code) {
                KeyRouter.shared.clearStepQueue()
            }
            return KeyRouter.route(code) ? nil : event
        }
        installScrollMonitor()
        blog("keyrouter installed")
    }

    /// Shared routing for hardware keys and interpreter steps.
    static func route(_ code: UInt16) -> Bool {
        MainActor.assumeIsolated {
            let engine = FocusEngine.shared
            if let modal = engine.modalHandler, modal(code) { return true }
            if engine.suspended { return [123, 124, 125, 126, 36, 49, 53, 64].contains(code) }
            return engine.handleKey(code)
        }
    }

    // MARK: drag interpreter

    private var anchorX = 0.0
    private var anchorY = 0.0
    private var stepsX = 0
    private var stepsY = 0
    private var gestureAxis = 0 // 0 undecided, 1 horizontal, 2 vertical
    private var absorbArmed = false
    private var absorbStamp = Date.distantPast

    private func armAbsorb() {
        absorbArmed = true
        absorbStamp = Date()
    }

    private func consumeAbsorb() -> Bool {
        guard absorbArmed, Date().timeIntervalSince(absorbStamp) < 0.45 else { return false }
        absorbArmed = false
        blog("drag absorb")
        return true
    }

    private var localScrollMonitor: Any?

    private func installScrollMonitor() {
        guard localScrollMonitor == nil else { return }
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            let dx = Double(event.scrollingDeltaX)
            let dy = Double(event.scrollingDeltaY)
            if dx != 0 || dy != 0 {
                KeyRouter.shared.handleScroll(dx: dx, dy: dy)
            }
            return nil
        }
        // No global scroll monitor: a wheel turn over
        // another app must never wake or scroll this one.
    }

    /// One drag interpreter for the whole app. The forked bridge
    /// forwards remote touch drags as scroll events; here a
    /// horizontal drag goes to the player's scrub claim when one
    /// is registered, and everything else becomes ordinary key
    /// steps at a steady threshold — focus glides item by item
    /// the way tvOS does. A drag that produced steps (or a
    /// scrub) absorbs the bridge's lift step, so one gesture
    /// never moves anything twice.
    func handleScroll(dx: Double, dy: Double) {
        probeNote(dx: dx, dy: dy)
        // Axis lock: a gesture counts as the direction it
        // started in, and its other-axis drift is dropped.
        // Without this, a mostly-down swipe in the settings
        // panel leaked sideways steps that changed values
        // while the user only meant to move between rows
        // (the "mystery switching"), and diagonal shelf
        // swipes jumped rows.
        let dominantY = abs(probeDY) >= abs(probeDX)
        if dx != 0, !dominantY {
            var consumed = false
            _ = MainActor.assumeIsolated {
                if let scrub = FocusEngine.shared.scrubHandler { consumed = scrub(dx) }
            }
            if consumed { gestureScrubbed = true }
            if !consumed {
                // Anchor stepping: a step fires for each
                // full stride travelled from where the
                // previous step fired (first stride is
                // shorter, so a deliberate 40-unit drag
                // still moves exactly once).
                while stepsX < 8 {
                    let stride = stepsX == 0 ? 25.0 : 45.0
                    if probeDX - anchorX >= stride {
                        anchorX += stride; stepsX += 1; probeSteps += 1; enqueueStep(124)
                    } else if anchorX - probeDX >= stride {
                        anchorX -= stride; stepsX += 1; probeSteps += 1; enqueueStep(123)
                    } else { break }
                }
            }
        }
        if dx != 0, dominantY { anchorX = probeDX }
        if dy != 0, dominantY {
            // Vertical steps are shelf hops: a coarser
            // stride and at most three per gesture, so
            // one swipe lands on the next shelf instead
            // of skipping over it.
            while stepsY < 3 {
                let stride = stepsY == 0 ? 55.0 : 100.0
                if probeDY - anchorY >= stride {
                    anchorY += stride; stepsY += 1; probeSteps += 1; enqueueStep(125)
                } else if anchorY - probeDY >= stride {
                    anchorY -= stride; stepsY += 1; probeSteps += 1; enqueueStep(126)
                } else { break }
            }
        }
        if dy != 0, !dominantY { anchorY = probeDY }
    }

    // MARK: drag probe (temporary calibration logging)

    private var probeDX = 0.0
    private var probeDY = 0.0
    private var probeEvents = 0
    private var probeSteps = 0
    private var probeFlush: Task<Void, Never>?
    private var gestureStart: Date?
    private var gestureScrubbed = false

    /// One summary line per gesture: raw totals the app
    /// actually received, so the step threshold and the scrub
    /// gain can be calibrated from real drags instead of
    /// guesses.
    private func probeNote(dx: Double, dy: Double) {
        if probeEvents == 0 {
            gestureStart = Date()
            gestureScrubbed = false
            anchorX = 0
            anchorY = 0
            stepsX = 0
            stepsY = 0
            gestureAxis = 0
            clearStepQueue()
        }
        probeDX += dx
        probeDY += dy
        probeEvents += 1
        probeFlush?.cancel()
        probeFlush = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self.finishGesture() }
        }
    }

    @MainActor
    private func finishGesture() {
        // Gesture end: release velocity adds momentum steps
        // (focus only — the scrub has its own mapping). Must
        // run on the main actor: route() assumes it, and
        // calling it from the flush task's pool thread traps
        // in MainActor.assumeIsolated (two crashes, 22:22 /
        // 22:24 on 2026-12-02).
        let totalX = probeDX
        let totalY = probeDY
        let elapsed = Date().timeIntervalSince(gestureStart ?? Date()) - 0.25
        let velocity = max(abs(totalX), abs(totalY)) / max(elapsed, 0.05)
        // No momentum bonus: where the finger stops is
        // where the focus stops.
        let bonus = 0
        _ = velocity
        blog("dragprobe dx=\(Int(totalX)) dy=\(Int(totalY)) events=\(probeEvents) steps=\(probeSteps) v=\(Int(velocity)) bonus=\(bonus)")
        probeDX = 0
        probeDY = 0
        probeEvents = 0
        probeSteps = 0
    }

    // MARK: step pacer

    private var stepQueue: [UInt16] = []
    private var stepDraining = false

    /// True while a drag batch is draining. The focus
    /// engine reads this to keep scroll drags from
    /// flinging through the top row into the sidebar.
    var isDraining: Bool { stepDraining }

    /// Drag steps release one at a time on a 35 ms cadence
    /// instead of bursting inside a single runloop tick: a
    /// burst teleports the focus several cells at once (the
    /// landing point reads as random), a paced stream glides
    /// and stays readable. The queue is short (<= 14) and a
    /// real key press clears it.
    func enqueueStep(_ code: UInt16) {
        MainActor.assumeIsolated {
            stepQueue.append(code)
            if stepQueue.count > 6 { stepQueue.removeFirst(stepQueue.count - 6) }
            guard !stepDraining else { return }
            stepDraining = true
            Task { @MainActor in
                while !self.stepQueue.isEmpty {
                    // One step per beat, always: the focus
                    // visibly passes each card, so a drag
                    // can be stopped on the intended one.
                    // (Coalescing the backlog into a single
                    // pass teleported the focus and made
                    // landings feel arbitrary; the shelf's
                    // single spring absorbs the retargets.)
                    let batch = [self.stepQueue[0]]
                    self.stepQueue.removeFirst(batch.count)
                    var hitWall = false
                    for next in batch {
                        let engine = FocusEngine.shared
                        let before = engine.stateSignature
                        _ = KeyRouter.route(next)
                        let after = engine.stateSignature
                        if before == after, [123, 124, 125, 126].contains(next) { hitWall = true; break }
                    }
                    if hitWall { self.stepQueue.removeAll(); break }
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
                self.stepDraining = false
            }
        }
    }

    func clearStepQueue() {
        MainActor.assumeIsolated { stepQueue.removeAll() }
    }
}

extension Array {
    /// Split into consecutive rows of `size` (the last row may be short).
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0, !isEmpty else { return [] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
