import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A workspace switch draws its selection on two rows and reveals the new one. The reveal moved the list there on
/// the `move` spring whatever the distance, and every frame of that spring realized the rows of the place it passed:
/// a switch to a workspace 765 rows away set up 344 rows for about 40 in view (large-session benchmark, 1,500
/// workspaces), the more the farther it went. A reveal that leaves no row in view now jumps, in the turn of the
/// switch, so a switch sets up at most the rows the list realizes at one place, at 200 workspaces as at 2,000, near
/// as far, and the frame that shows the new selection shows its row.
///
/// These tests need a window on an awake screen: off one every reveal snaps and they prove nothing. The first three
/// read the list in the turn of the change; the last three run the display's frames.
@MainActor @Suite(.serialized) struct SidebarSwitchRowWorkTests {
    final class Harness {
        let model: SidebarModel
        let sidebar: SidebarView
        let window: NSWindow
        let ids: [WorkspaceID]
        var list: SidebarListView { sidebar.list }
        var clip: NSClipView { list.enclosingScrollView!.contentView }
        var offset: CGFloat { clip.bounds.minY }
        private var observer: (any NSObjectProtocol)?
        /// How many times the clip moved since the last `startCounting`: one for a jump, one a frame for a slide.
        private(set) var moves = 0

        /// `count` loose workspaces in one machine's section, the first selected, in a window on screen `height` tall.
        init(_ count: Int, height: CGFloat = 900) {
            _ = NSApplication.shared
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            ids = (0..<count).map { WorkspaceID("switch-\($0)") }
            let nodes = ids.map { SidebarNode.workspace(SidebarWorkspace(id: $0, title: $0.rawValue)) }
            model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], activeWorkspaceID: ids.first)
            sidebar = SidebarView(model: model, design: DesignSettings())
            window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 260, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = sidebar
            sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: height)
            window.orderFrontRegardless()
            sidebar.renderNow()
            sidebar.layoutSubtreeIfNeeded()
            let clip = clip
            observer = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip,
                                                              queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.moves += 1 }
            }
        }

        func close() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            window.close()
        }

        func startCounting() {
            _ = list.listWork.take()
            moves = 0
        }

        func select(_ index: Int) {
            model.apply(.select(ids[index]))
            sidebar.renderNow()
        }

        /// Whether workspace `index`'s row lies wholly in view.
        func shows(_ index: Int) -> Bool {
            guard let row = list.displayed.row(for: .workspace(ids[index])) else { return false }
            return row.y >= offset - 0.5 && row.maxY <= clip.bounds.maxY + 0.5
        }

        /// The rows in view from the list's top.
        var fold: Int { list.displayed.rowIndices(from: 0, to: clip.bounds.height).count }

        /// The last workspace whose row lies wholly in view.
        var lastShown: Int { ids.indices.last(where: shows) ?? 0 }

        /// The rows the list realizes where it stands: the rows in view and its overscan.
        var realizedWindow: Int {
            let rect = list.realizationRect()
            return list.displayed.rowIndices(from: rect.minY, to: rect.maxY).count
        }

        /// Waits until the list rests with workspace `index` in view: no move of the clip for 150 ms.
        func rest(showing index: Int) async -> Bool {
            await rest { self.shows(index) }
        }

        /// Waits until the clip has not moved for 150 ms and `done` holds; false after 5 s without it.
        func rest(until done: () -> Bool = { true }) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            var last = offset, still = 0
            while ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
                if offset == last { still += 1 } else { (last, still) = (offset, 0) }
                if still >= 15, done() { return true }
            }
            return false
        }

        /// The work of one switch to workspace `index`, read when the switch returns: its own turn.
        func switchInTurn(to index: Int) -> Switch {
            startCounting()
            let from = offset, start = ContinuousClock.now
            select(index)
            let turn = ContinuousClock.now - start
            return measured(index, from: from, inTurn: list.listWork.reading.rowsConfigured, turn: turn)
        }

        /// The work of one switch to workspace `index`, read once the list rests there: its turn and the frames after.
        func switchAndRest(to index: Int) async -> Switch {
            startCounting()
            let from = offset, start = ContinuousClock.now
            select(index)
            let turn = ContinuousClock.now - start, inTurn = list.listWork.reading.rowsConfigured
            let rested = await rest(showing: index)
            var result = measured(index, from: from, inTurn: inTurn, turn: turn)
            result.rested = rested
            return result
        }

        private func measured(_ index: Int, from: CGFloat, inTurn: Int, turn: Duration) -> Switch {
            let work = list.listWork.take()
            return Switch(configured: work.rowsConfigured, laidOut: work.rowsLaidOut, walked: work.itemsWalked,
                          configuredInTurn: inTurn, moves: moves, travel: abs(offset - from), rested: shows(index),
                          window: realizedWindow, turn: turn)
        }
    }

    struct Switch: CustomStringConvertible {
        var configured: Int, laidOut: Int, walked: Int
        /// Rows set up before the selection change returned: in the switch's own turn.
        var configuredInTurn: Int
        /// Moves of the clip: one for a jump, one a frame for a slide.
        var moves: Int
        var travel: CGFloat
        /// The list shows the selected row.
        var rested: Bool
        /// The rows the list realizes where it ended.
        var window: Int
        /// How long the selection change took to return.
        var turn: Duration

        var description: String {
            let ms = Double(turn.components.attoseconds) / 1e15 + Double(turn.components.seconds) * 1e3
            return "configured \(configured) (\(configuredInTurn) in its turn of \(String(format: "%.2f", ms)) ms), laid out \(laidOut), "
                + "walked \(walked), clip moves \(moves), travel \(Int(travel)) pt, list window \(window) rows"
        }
    }

    /// Movement animates until `restore`, as it does for a person with Reduce Motion off.
    struct Animating {
        private let old = (DesignSettings.shared.animationsEnabled, DesignSettings.shared.disabledAnimationCategories,
                           Motion.reduceMotionOverride)

        init() {
            DesignSettings.shared.animationsEnabled = true
            DesignSettings.shared.disabledAnimationCategories.remove(.sidebar)
            Motion.reduceMotionOverride = false
        }

        func restore() {
            (DesignSettings.shared.animationsEnabled, DesignSettings.shared.disabledAnimationCategories,
             Motion.reduceMotionOverride) = old
        }
    }

    /// A window here can slide its list: the main screen is awake and animations have a speed.
    static func hasAwakeScreen() -> Bool {
        guard let screen = NSScreen.main, !DisplaySleep.shared.isAsleep(screen) else { return false }
        return Motion.speed != .off
    }

    /// A window shown here also slides: its display advances frames and WindowServer keeps it in sight. A host can
    /// show an awake display that advances none, or one that covers every window (a shared CI host, a session
    /// behind the login window): nothing slides there.
    static func slidesHere() async -> Bool {
        guard hasAwakeScreen(), let screen = NSScreen.main else { return false }
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView()
        window.orderFrontRegardless()
        defer { window.close() }
        guard await FrameProbe().frameArrives(on: screen) else { return false }
        try? await Task.sleep(for: .milliseconds(300)) // WindowServer's report of what covers the window
        return Motion.canAnimate(in: window.contentView)
    }

    @MainActor private final class FrameProbe: NSObject {
        private var link: CADisplayLink?
        private var arrived: CheckedContinuation<Bool, Never>?

        func frameArrives(on screen: NSScreen) async -> Bool {
            let link = screen.displayLink(target: self, selector: #selector(frame(_:)))
            self.link = link
            let timeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                self?.finish(false)
            }
            defer { timeout.cancel() }
            return await withCheckedContinuation { continuation in
                arrived = continuation
                link.add(to: .main, forMode: .common)
            }
        }

        @objc private func frame(_: CADisplayLink) { finish(true) }

        private func finish(_ result: Bool) {
            link?.invalidate()
            link = nil
            arrived?.resume(returning: result)
            arrived = nil
        }
    }

    /// A list of `count` workspaces that can animate, at its top with the first workspace selected.
    private static func list(_ count: Int) throws -> Harness {
        let h = Harness(count)
        guard Motion.canAnimate(in: h.clip), Motion.sidebar.animatesMovement(in: h.window), h.shows(0), h.offset == 0,
              h.fold >= 10, h.fold + 8 < count else {
            h.close()
            throw Unusable(why: "\(count) workspaces: the test window cannot animate, or shows \(h.fold) rows at \(h.offset)")
        }
        return h
    }

    /// `list`, once its window's first display pass is behind it: the scroll view tiles there, which ends a slide
    /// begun before it.
    private static func shownList(_ count: Int) async throws -> Harness {
        let h = try list(count)
        guard await h.rest(), Motion.canAnimate(in: h.clip), h.shows(0) else {
            h.close()
            throw Unusable(why: "\(count) workspaces: the shown test window cannot animate, or rests at \(h.offset)")
        }
        return h
    }

    struct Unusable: Error { var why: String }

    static let farNames = ["far down", "to the end", "far up"]
    static let nearNames = ["near", "nearly a viewport"]

    /// The switches past the view of one list of `count` workspaces, each read in its own turn: far down (the middle
    /// of the list), to its end, far up (back to the first row).
    private static func farSwitches(_ count: Int) throws -> [String: Switch] {
        let h = try list(count)
        defer { h.close() }
        var result: [String: Switch] = [:]
        for (name, index) in zip(farNames, [count / 2, count - 1, 0]) {
            let measured = h.switchInTurn(to: index)
            print("SWITCHROWS read=turn workspaces=\(count) switch=\"\(name)\" \(measured)")
            result[name] = measured
        }
        return result
    }

    /// A switch to a workspace past the view shows its row when it returns, in one move of the list, and sets up the
    /// rows the list realizes at one place: the same count at 200 workspaces as at 2,000, whatever the distance.
    @Test(.enabled("needs a window on an awake screen: off one no reveal slides") { await hasAwakeScreen() })
    func aSwitchPastTheViewSetsUpOnePlaceOfRowsAtAnySize() throws {
        let motion = Animating()
        defer { motion.restore() }
        let small = try Self.farSwitches(200), large = try Self.farSwitches(2_000)
        for (count, switches) in [(200, small), (2_000, large)] {
            for name in Self.farNames {
                let measured = try #require(switches[name])
                #expect(measured.rested && measured.moves == 1, "\(count) workspaces, \(name): \(measured)")
                #expect(measured.configured > 0 && measured.configured <= measured.window,
                        "\(count) workspaces, \(name): set up \(measured.configured) rows, the list realizes \(measured.window)")
                // The jump realizes twice (the clip's own report of its move, then the scroll's): two passes of one place.
                #expect(measured.laidOut <= measured.window * 2,
                        "\(count) workspaces, \(name): laid out \(measured.laidOut) rows, the list realizes \(measured.window)")
                #expect(measured.walked == 0, "\(count) workspaces, \(name): a switch read \(measured.walked) listed rows")
            }
        }
        for name in Self.farNames {
            let (a, b) = (try #require(small[name]), try #require(large[name]))
            #expect(a.configured == b.configured && a.laidOut == b.laidOut, "\(name): at 200 workspaces \(a); at 2,000 workspaces \(b)")
        }
    }

    /// A reload that reveals the selection past the view (the selected row moved far, a structural change with a
    /// new selection) jumps there in its own turn: the same rule, through the reload's scroll. It sets up the rows of
    /// two places at most: the one it redraws and the one it goes to.
    @Test(.enabled("needs a window on an awake screen: off one no reveal slides") { await hasAwakeScreen() })
    func aReloadThatRevealsPastTheViewJumps() throws {
        let motion = Animating()
        defer { motion.restore() }
        let h = try Self.list(2_000)
        defer { h.close() }
        let before = h.realizedWindow
        h.model.apply(.select(h.ids[1_200]))
        h.startCounting()
        h.list.reload(animated: true)
        let work = h.list.listWork.take()
        #expect(h.shows(1_200) && h.moves == 1, "the reload left the list at \(h.offset) after \(h.moves) moves")
        #expect(work.rowsConfigured <= before + h.realizedWindow,
                "set up \(work.rowsConfigured) rows; the list realized \(before) where it was and \(h.realizedWindow) where it is")
    }

    /// Reveal Workspace in Sidebar on a row past the view jumps to it in its own turn.
    @Test(.enabled("needs a window on an awake screen: off one no reveal slides") { await hasAwakeScreen() })
    func revealInSidebarPastTheViewJumps() throws {
        let motion = Animating()
        defer { motion.restore() }
        let h = try Self.list(2_000)
        defer { h.close() }
        h.startCounting()
        #expect(h.list.revealRow(h.ids[1_400], centre: true))
        let work = h.list.listWork.take()
        #expect(h.shows(1_400) && h.moves == 1, "the reveal left the list at \(h.offset) after \(h.moves) moves")
        #expect(work.rowsConfigured <= h.realizedWindow, "set up \(work.rowsConfigured) rows, the list realizes \(h.realizedWindow)")
    }

    /// The switches of one list of `count` workspaces on the display's frames, in order: near (a row a few past the
    /// fold), nearly a viewport (the longest reveal that still slides), far down (the middle of the list), to its
    /// end, far up (back to the first row).
    private static func switches(_ count: Int) async throws -> [String: Switch] {
        let h = try await shownList(count)
        defer { h.close() }
        var result: [String: Switch] = [:]
        for name in nearNames + farNames {
            let index = switch name {
            case "near": h.lastShown + 4
            case "nearly a viewport": h.lastShown + h.fold - 5
            case "far down": count / 2
            case "to the end": count - 1
            default: 0
            }
            let measured = await h.switchAndRest(to: index)
            print("SWITCHROWS read=rest workspaces=\(count) switch=\"\(name)\" \(measured)")
            try #require(measured.rested, "\(count) workspaces, \(name): the list did not rest on its row: \(measured)")
            result[name] = measured
        }
        return result
    }

    /// The same with the frames that follow the switch, and with the switches that slide: near or far, at 200
    /// workspaces or 2,000, one switch sets up no more rows than the list realizes at one place (the whole slide of a
    /// near one, not each frame of it), and the same number at both sizes.
    @Test(.enabled("needs a display that advances frames and a window in sight") { await slidesHere() })
    func aSwitchSetsUpNoMoreRowsThanTheListRealizesAtAnySizeAndDistance() async throws {
        let motion = Animating()
        defer { motion.restore() }
        let small = try await Self.switches(200), large = try await Self.switches(2_000)
        for (count, switches) in [(200, small), (2_000, large)] {
            for name in Self.nearNames + Self.farNames {
                let measured = try #require(switches[name])
                #expect(measured.configured <= measured.window,
                        "\(count) workspaces, \(name): set up \(measured.configured) rows, the list realizes \(measured.window)")
                #expect(measured.laidOut <= measured.window * 2,
                        "\(count) workspaces, \(name): laid out \(measured.laidOut) rows, the list realizes \(measured.window)")
                #expect(measured.walked == 0, "\(count) workspaces, \(name): a switch read \(measured.walked) listed rows")
                if Self.nearNames.contains(name) {
                    #expect(measured.moves > 2 && measured.travel < 900, "\(count) workspaces, \(name) did not slide: \(measured)")
                } else {
                    // Past the view: the jump, and at an end of the list the scroll view's own settle on its inset.
                    #expect(measured.moves <= 2 && measured.configuredInTurn == measured.configured, "\(count) workspaces, \(name): \(measured)")
                }
            }
        }
        for name in Self.nearNames + Self.farNames {
            let (a, b) = (try #require(small[name]), try #require(large[name]))
            #expect(a.configured == b.configured, "\(name): at 200 workspaces \(a); at 2,000 workspaces \(b)")
            // A slide may count a row at the window's edge once more in a frame; a jump's passes are fixed.
            if Self.farNames.contains(name) { #expect(a.laidOut == b.laidOut, "\(name): at 200 workspaces \(a); at 2,000 workspaces \(b)") }
        }
    }

    /// A reveal within the view still slides in on the `move` spring: the rows that stay in view carry the eye.
    @Test(.enabled("needs a display that advances frames and a window in sight") { await slidesHere() })
    func aSwitchWithinTheViewStillSlides() async throws {
        let motion = Animating()
        defer { motion.restore() }
        let h = try await Self.shownList(2_000)
        defer { h.close() }
        let index = h.fold + 4, start = h.offset
        h.startCounting()
        h.select(index)
        #expect(!h.shows(index) && h.offset == start, "the row was in view when the switch returned: nothing slid")
        #expect(await h.rest(showing: index) && h.moves > 2, "the list moved \(h.moves) times, to \(h.offset)")
    }

    /// A switch past the view while a near one still slides ends on its own row: the slide does not carry the list back.
    @Test(.enabled("needs a display that advances frames and a window in sight") { await slidesHere() })
    func aSwitchPastTheViewDuringASlideEndsOnItsRow() async throws {
        let motion = Animating()
        defer { motion.restore() }
        let h = try await Self.shownList(2_000)
        defer { h.close() }
        let start = h.offset
        h.select(h.fold + 4)
        for _ in 0..<40 where h.offset == start { try? await Task.sleep(for: .milliseconds(4)) }
        #expect(h.offset != start && !h.shows(h.fold + 4), "the near slide was not under way: the list is at \(h.offset)")
        h.startCounting()
        h.select(1_500)
        #expect(h.shows(1_500), "the switch left the list at \(h.offset)")
        try? await Task.sleep(for: .milliseconds(500))
        #expect(h.shows(1_500) && h.moves <= 2, "the slide went on under the jump: \(h.moves) moves, the list rests at \(h.offset)")
    }
}
