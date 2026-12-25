import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A workspace switch draws its selection on two rows and reveals the new one. The reveal moved the list there on
/// the `move` spring whatever the distance, and every frame of that spring realized the rows of the place it passed:
/// a switch to a workspace 765 rows away set up 344 rows for about 40 in view (large-session benchmark, 1,500
/// workspaces), the more the farther it went. A reveal that leaves no row in view now jumps, in the turn of the
/// switch, so a switch sets up at most the rows the list realizes at one place, at 200 workspaces as at 2,000, near
/// as far, and the frame that shows the new selection shows its row.
///
/// The jump lands on rows standing in their slots: a reload that moves the selected row there applies without motion
/// where the list lands, a row still opening there stands open, and a slide still under way ends. The rule measures
/// the rows in sight, the clip less what covers its ends.
///
/// These tests need a window on an awake screen: off one every reveal snaps and they prove nothing. The first six
/// read the list in the turn of the change; the last three run the display's frames.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarSwitchRowWorkTests {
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
        /// Where the clip stood after each of those moves, in order.
        private(set) var stops: [CGFloat] = []

        /// `count` loose workspaces in one machine's section, the first selected, in a window on screen `height` tall.
        /// With `folded`, the workspaces of that range are the members of one collapsed group in their place.
        init(_ count: Int, height: CGFloat = 900, folded: Range<Int>? = nil) {
            _ = NSApplication.shared
            ids = (0..<count).map { WorkspaceID("switch-\($0)") }
            model = SidebarModel(sections: Harness.sections(ids, folded: folded), activeWorkspaceID: ids.first)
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
                MainActor.assumeIsolated { self?.noteMove() }
            }
        }

        /// One machine's section of `ids` as loose workspaces, in that order; with `folded`, the workspaces of that
        /// range are the members of one group in their place, `collapsed` or open.
        static func sections(_ ids: [WorkspaceID], folded: Range<Int>? = nil, collapsed: Bool = true) -> [SidebarSection] {
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            var nodes = ids.map { SidebarNode.workspace(SidebarWorkspace(id: $0, title: $0.rawValue)) }
            if let folded {
                let members = ids[folded].map { SidebarWorkspace(id: $0, title: $0.rawValue) }
                let group = SidebarGroup(id: GroupID("switch-fold"), name: "Fold", isCollapsed: collapsed, workspaces: members)
                nodes.replaceSubrange(folded, with: [SidebarNode.group(group)])
            }
            return [SidebarSection(kind: .machine(machine), nodes: nodes)]
        }

        func close() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            window.close()
        }

        func startCounting() {
            _ = list.listWork.take()
            moves = 0
            stops = []
        }

        private func noteMove() {
            moves += 1
            stops.append(offset)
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
                          configuredInTurn: inTurn, moves: moves, stops: stops, travel: abs(offset - from), rested: shows(index),
                          window: realizedWindow, turn: turn)
        }
    }

    struct Switch: CustomStringConvertible {
        var configured: Int, laidOut: Int, walked: Int
        /// Rows set up before the selection change returned: in the switch's own turn.
        var configuredInTurn: Int
        /// Moves of the clip: one for a jump, one a frame for a slide.
        var moves: Int
        /// Where the clip stood after each move, in order.
        var stops: [CGFloat]
        var travel: CGFloat
        /// The list shows the selected row.
        var rested: Bool
        /// The rows the list realizes where it ended.
        var window: Int
        /// How long the selection change took to return.
        var turn: Duration
        /// The clip stood at one place after every move: it landed once and stayed (a jump), within half a point.
        var landedOnce: Bool {
            guard let last = stops.last else { return false }
            return stops.allSatisfy { abs($0 - last) <= 0.5 }
        }

        var description: String {
            let ms = Double(turn.components.attoseconds) / 1e15 + Double(turn.components.seconds) * 1e3
            let at = moves > 4 ? "" : " at \(stops)"
            return "configured \(configured) (\(configuredInTurn) in its turn of \(String(format: "%.2f", ms)) ms), laid out \(laidOut), "
                + "walked \(walked), clip moves \(moves)\(at), travel \(Int(travel)) pt, "
                + "list window \(window) rows"
        }
    }

    /// Movement animates until `restore`, as it does for a person with Reduce Motion off, at the normal speed, and
    /// rows new to the list open (`ui.animations.newWorkspace`, off by default: a group that opens lists workspace rows).
    struct Animating {
        private let old = (DesignSettings.shared.animationsEnabled, DesignSettings.shared.disabledAnimationCategories,
                           Motion.reduceMotionOverride)
        private let speed = DesignSettings.shared.animationSpeed
        private let kinds = DesignSettings.shared.enabledAnimations

        init() {
            DesignSettings.shared.animationsEnabled = true
            DesignSettings.shared.disabledAnimationCategories.remove(.sidebar)
            DesignSettings.shared.animationSpeed = .normal
            DesignSettings.shared.enabledAnimations.insert(.newWorkspace)
            Motion.reduceMotionOverride = false
        }

        func restore() {
            (DesignSettings.shared.animationsEnabled, DesignSettings.shared.disabledAnimationCategories,
             Motion.reduceMotionOverride) = old
            DesignSettings.shared.animationSpeed = speed
            DesignSettings.shared.enabledAnimations = kinds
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

    /// A list of `count` workspaces that can animate, at its top with the first workspace selected. With `folded`,
    /// the workspaces of that range are the members of one collapsed group.
    private static func list(_ count: Int, folded: Range<Int>? = nil) throws -> Harness {
        let h = Harness(count, folded: folded)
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

    /// Why workspace `index`'s row does not stand whole in its slot now, nil when it does: it has no view, the view
    /// is off the slot or not opaque, the row is still opening, or the view is on a spring of the render server
    /// (`RowMotion`: an additive spring of its position or its size).
    private static func notWhole(_ index: Int, in h: Harness) -> String? {
        let key = SidebarRowKey.workspace(h.ids[index])
        guard let row = h.list.displayed.row(for: key) else { return "the list has no row for it" }
        guard let view = h.list.rowViews[key] else { return "its row has no view" }
        let slot = h.list.frame(for: row)
        let springs = view.layer.map { layer in
            (layer.animationKeys() ?? []).filter { name in
                (layer.animation(forKey: name) as? CASpringAnimation).map {
                    $0.isAdditive && ($0.keyPath == "position" || $0.keyPath == "bounds.size")
                } ?? false
            }.count
        } ?? 0
        let opening = h.list.openingRows[key] != nil
        if view.frame == slot, view.alphaValue == 1, springs == 0, !opening { return nil }
        return "its view is at \(view.frame), alpha \(view.alphaValue), on \(springs) springs, "
            + "\(opening ? "still opening" : "not opening"); its slot is \(slot)"
    }

    /// A reload that moves the selected row past the view (Move to Top, a sort) lands on the row standing in its
    /// slot: the list jumps first and the rows take their places there with no motion. Applied with motion and then
    /// jumped, the row crossed the list on its spring after the list was there, its slot empty meanwhile.
    @Test(.enabled("needs a window on an awake screen: off one no reveal slides") { await hasAwakeScreen() })
    func aReloadThatMovesTheSelectedRowPastTheViewShowsItInItsSlot() throws {
        let motion = Animating()
        defer { motion.restore() }
        let h = try Self.list(2_000)
        defer { h.close() }
        try #require(h.list.rowViews[.workspace(h.ids[0])] != nil, "the selected row has no view before it moves")
        var order = h.ids
        let selected = order.removeFirst()
        order.insert(selected, at: 1_500)
        h.model.noteUserIntent()
        h.model.sections = Harness.sections(order)
        h.startCounting()
        h.list.reload(animated: true)
        #expect(h.shows(0) && h.moves == 1, "the reload left the list at \(h.offset) after \(h.moves) moves")
        let fault = Self.notWhole(0, in: h)
        #expect(fault == nil, "the selected row after the reload: \(fault ?? "")")
    }

    /// Reveal Workspace in Sidebar on a row a group just let out, past the view: the row stands whole where the list
    /// lands, under its flash. Its open was armed for a slide to it; after a jump its gap is open already, and a row
    /// growing from nothing in it shows an empty slot.
    @Test(.enabled("needs a window on an awake screen: off one no reveal slides") { await hasAwakeScreen() })
    func revealInSidebarPastTheViewShowsARowStillOpeningWhole() throws {
        let motion = Animating()
        defer { motion.restore() }
        let members = 1_400..<1_410
        let h = try Self.list(2_000, folded: members)
        defer { h.close() }
        let key = SidebarRowKey.workspace(h.ids[1_404])
        try #require(h.list.displayed.row(for: key) == nil, "the collapsed group lists its member")
        h.model.noteUserIntent()
        h.model.sections = Harness.sections(h.ids, folded: members, collapsed: false)
        h.list.reload(animated: true)
        try #require(h.list.openingRows[key] != nil && h.list.rowViews[key] == nil && h.offset == 0,
                     "the group's member is not opening out of view, or the list moved to \(h.offset): nothing to show here")
        h.startCounting()
        #expect(h.list.revealRow(h.ids[1_404], centre: true))
        #expect(h.shows(1_404) && h.moves == 1, "the reveal left the list at \(h.offset) after \(h.moves) moves")
        let fault = Self.notWhole(1_404, in: h)
        #expect(fault == nil, "the revealed row: \(fault ?? "")")
        #expect(h.list.revealFlash?.key == key, "the flash is not on the revealed row")
    }

    /// The rule measures the rows in sight: with the clip's top covered (the traffic lights' band; the Needs You tray
    /// covers its end the same way), a scroll longer than the rows that show jumps, though it is shorter than the clip.
    @Test(.enabled("needs a window on an awake screen: off one no reveal slides") { await hasAwakeScreen() })
    func aScrollLongerThanTheRowsInSightJumpsThoughShorterThanTheClip() throws {
        let motion = Animating()
        defer { motion.restore() }
        let h = try Self.list(2_000)
        defer { h.close() }
        let clip = h.clip.bounds.height, covered = (clip / 3).rounded()
        h.list.stickyTopInset = covered
        try #require(h.offset == 0 && h.list.coveredEnds.top == covered && h.list.coveredEnds.bottom == 0,
                     "the list is at \(h.offset) with \(h.list.coveredEnds) covered")
        let sight = clip - covered
        #expect(h.list.slides(to: sight - 1) && !h.list.slides(to: sight) && !h.list.slides(to: clip - 1),
                "a scroll of less than the \(sight) pt in sight slides; one of that or more jumps")
        h.startCounting()
        h.list.scrollClip(to: clip - 1, animated: true)
        #expect(h.offset == clip - 1 && h.moves == 1, "the scroll left the list at \(h.offset) after \(h.moves) moves")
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
                    // Past the view: the jump, with every row set up in its turn. The clip stays within half a point
                    // of where the jump put it, so no frame shows the list at a third place.
                    #expect(measured.configuredInTurn == measured.configured, "\(count) workspaces, \(name): \(measured)")
                    #expect(measured.landedOnce, "\(count) workspaces, \(name): the list moved on after its jump: \(measured)")
                    // At an end of the list the scroll view puts the clip half a point from where the reveal put it
                    // and the reveal answers: 2 moves with this change alone, 4 in a tree that also holds the other
                    // sidebar scroll changes of 2026-12 (the stops read x, x - 0.5, x, x - 0.5). One move is the aim.
                    // Until the jump lands where the scroll view keeps the clip, more than 2 is a known issue.
                    withKnownIssue("a jump to an end of the list trades half a point with the scroll view", isIntermittent: true) {
                        #expect(measured.moves <= 2, "\(count) workspaces, \(name): \(measured)")
                    }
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
        // The far switch must come while the near slide is under way. A loaded host can miss that window (the slide
        // not begun, or over, when this task runs again), so a try that missed it runs again on a new list.
        var caught = false
        for _ in 0..<3 where !caught { caught = try await Self.switchPastTheViewDuringASlide() }
        #expect(caught, "in 3 tries the near slide was never under way when the far switch came")
    }

    /// One try of `aSwitchPastTheViewDuringASlideEndsOnItsRow`: false when the near slide was not under way at the
    /// far switch, so the try showed nothing.
    private static func switchPastTheViewDuringASlide() async throws -> Bool {
        let h = try await shownList(2_000)
        defer { h.close() }
        let start = h.offset
        h.select(h.fold + 4)
        for _ in 0..<40 where h.offset == start { try? await Task.sleep(for: .milliseconds(4)) }
        guard h.offset != start, !h.shows(h.fold + 4) else { return false }
        h.startCounting()
        h.select(1_500)
        #expect(h.shows(1_500), "the switch left the list at \(h.offset)")
        try? await Task.sleep(for: .milliseconds(500))
        #expect(h.shows(1_500) && h.moves <= 2, "the slide went on under the jump: \(h.moves) moves, the list rests at \(h.offset)")
        return true
    }
}
