import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Aziz, 2026-12-08, of a held New Tab key: the tabs come slower with every tab the pane already holds. A new tab at
/// the end of a row that overflows scrolls the row by one tab, and the strip gave EVERY tab of the pane a scroll
/// animation for it (and, where the scroll's rounding changed a width by a pixel, a size animation and a new layout
/// of its parts), so a key's own turn cost as much as the pane held tabs.
///
/// What a new tab may cost: the tabs that can show while the row scrolls (the pane's width of them, about ten, and
/// the few the scroll's travel can bring in). A tab farther out takes no motion and no layout of its parts. And what
/// a person sees is the same in every frame: a tab that comes into view in a second change, while the scroll of the
/// first still runs, moves on edge to edge with its neighbours (it does not start from its end place).
///
/// The seam is `TabCloseMotionTests`': the strip in the app's pane content in no window, each 120 Hz tick read from
/// the layers' animations as the render server evaluates them; time passes by making every animation older (`age`).
@MainActor @Suite(.serialized) struct ANewTabMovesOnlyTheTabsThatCanShowTests {
    /// A strip of `count` tabs in the rig's 900 pt pane, the last one selected and in view, nothing moving.
    static func strip(_ count: Int) throws -> TabCloseMotionTests.Rig {
        let tabs = TabCloseMotionTests.tabs(count)
        let rig = TabCloseMotionTests.rig(tabs, selected: tabs[count - 1].id)
        rig.strip.reveal(tabs[count - 1].id, animated: false)
        rig.pane.layoutSubtreeIfNeeded()
        try #require(rig.strip.result.isOverflowing, "SETUP: \(count) tabs fit the pane, nothing is out of sight")
        try #require(TabCloseMotionTests.moveKeys(rig.strip).isEmpty, "SETUP: a strip move runs before the change")
        return rig
    }

    /// New Tab (or Reopen Closed Tab): `item` after the last tab, selected.
    static func open(_ item: TabItem, in rig: TabCloseMotionTests.Rig) {
        rig.model.tabs.append(item)
        rig.model.selectedID = item.id
        rig.strip.sync(fromModel: true)
        rig.pane.layoutSubtreeIfNeeded()
    }

    /// Close Tab on the last tab: the one before it is selected.
    static func closeLast(in rig: TabCloseMotionTests.Rig) {
        let index = rig.model.tabs.count - 1
        rig.model.selectedID = rig.model.tabs[index - 1].id
        rig.model.tabs.remove(at: index)
        rig.strip.sync(fromModel: true)
        rig.pane.layoutSubtreeIfNeeded()
    }

    /// What `strip` shows `seconds` later, with no wait: every animation in it begins that much earlier. The walk
    /// starts from every view's own layer: in no window a subview's layer is not yet a sublayer of its superview's,
    /// so a walk down from the strip's layer alone reaches no tab.
    static func age(_ strip: TabStripView, by seconds: CFTimeInterval) {
        var views: [NSView] = [strip]
        var layers: [CALayer] = []
        while let view = views.popLast() {
            if let layer = view.layer { layers.append(layer) }
            views.append(contentsOf: view.subviews)
        }
        var aged: Set<ObjectIdentifier> = []
        while let layer = layers.popLast() {
            guard aged.insert(ObjectIdentifier(layer)).inserted else { continue }
            for key in layer.animationKeys() ?? [] {
                guard let running = layer.animation(forKey: key), running.beginTime != 0,
                      let earlier = running.copy() as? CAAnimation else { continue }
                earlier.beginTime -= seconds
                layer.removeAnimation(forKey: key)
                layer.add(earlier, forKey: key)
            }
            if let mask = layer.mask { layers.append(mask) }
            layers.append(contentsOf: layer.sublayers ?? [])
        }
    }

    /// The cells of `strip` that carry a strip move.
    static func moving(_ strip: TabStripView) -> Set<TabID> {
        Set(strip.cells.filter { _, cell in (cell.layer.animationKeys() ?? []).contains { $0.hasPrefix(TabStripMove.keyPrefix) } }.keys)
    }

    /// The scroll parts `layer` carries: one key for every strip move that scrolled the row under it.
    static func scrollKeys(_ layer: CALayer) -> Set<String> {
        Set((layer.animationKeys() ?? []).filter { $0.hasPrefix(TabStripMove.keyPrefix) && $0.hasSuffix(TabStripMove.scrollSuffix) })
    }

    /// The tabs among `stayed` that show inside the tabs' clip in any tick of the next `seconds`.
    static func inSight(in strip: TabStripView, among stayed: Set<TabID>, seconds: CFTimeInterval) -> Set<TabID> {
        let begin = TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values)) ?? CACurrentMediaTime()
        let clip = strip.scrollingLayer.bounds
        var found: Set<TabID> = []
        for tick in 0..<Int((seconds * 120).rounded(.up)) {
            let time = begin + Double(tick) / 120
            for (id, cell) in strip.cells where stayed.contains(id) && !found.contains(id) {
                let at = TabCloseMotionTests.shown(cell, at: time)
                if at.width > 0.01, at.x + at.width > clip.minX, at.x < clip.maxX { found.insert(id) }
            }
        }
        return found
    }

    /// Every place, in the next `seconds` of `strip` tick by tick, where two neighbours among the tabs `stayed` are
    /// not edge to edge inside the tabs' clip.
    static func gaps(in strip: TabStripView, among stayed: Set<TabID>, seconds: CFTimeInterval) -> [String] {
        let cells = strip.cells.filter { stayed.contains($0.key) }
        let begin = TabCloseMotionTests.latestMoveBegin(Array(strip.cells.values)) ?? CACurrentMediaTime()
        let clip = strip.scrollingLayer.bounds
        var found: [String] = []
        for tick in 0..<Int((seconds * 120).rounded(.up)) {
            let time = begin + Double(tick) / 120
            let shown = cells.map { id, cell in (id: id, at: TabCloseMotionTests.shown(cell, at: time)) }
                .filter { $0.at.width > 0.01 }
                .sorted { $0.at.x < $1.at.x }
            for (left, right) in zip(shown, shown.dropFirst()) {
                let end = left.at.x + left.at.width
                // The place where the two meet (or the room or the overlap between them) is inside the clip.
                guard max(end, right.at.x) > clip.minX, min(end, right.at.x) < clip.maxX else { continue }
                let gap = right.at.x - end
                if abs(gap) > 0.75 { found.append("tick \(tick): \(right.id.rawValue) starts \(gap) pt from the end of \(left.id.rawValue)") }
            }
        }
        return found
    }

    /// The count row: a new tab in a pane of 25, 100 and 200 tabs that shows about ten. Before the fix every tab of
    /// the pane took the move (26, 101 and 201 cells).
    @Test(arguments: [25, 100, 200])
    func aNewTabMovesAndLaysOutOnlyTheTabsThatCanShow(_ count: Int) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = try Self.strip(count)
            let strip = rig.strip
            let layouts = Dictionary(uniqueKeysWithValues: strip.cells.map { ($0.key, $0.value.workCounts.layouts) })

            Self.open(TabItem(id: TabID("new"), title: "New tab"), in: rig)

            let clip = strip.scrollingLayer.bounds
            let width = max(1, strip.result.standardWidth)
            let moving = Self.moving(strip)
            try #require(moving.contains(TabID("new")), "the new tab did not open on a strip move")
            // The tabs the pane's width holds (one more for a tab cut at each end), and what one tab of scroll and a
            // tab's own reach can bring in at the leading side.
            let room = Int((clip.width / width).rounded(.up)) + 1
            #expect(moving.count <= room + 5, "a new tab in a pane of \(count) moved \(moving.count) tabs; the pane shows about \(room)")

            // Three tabs' width out of sight, and more: no motion, no layout of the parts.
            let far = strip.cells.filter { id, cell in
                layouts[id] != nil && (cell.frame.maxX < clip.minX - 3 * width || cell.frame.minX > clip.maxX + 3 * width)
            }
            try #require(!far.isEmpty, "SETUP: no tab of the \(count) is three tabs out of sight")
            let farMoving = far.keys.filter { moving.contains($0) }.count
            let farLaidOut = far.reduce(0) { $0 + $1.value.workCounts.layouts - (layouts[$1.key] ?? 0) }
            #expect(farMoving == 0, "\(farMoving) of the \(far.count) tabs out of sight took the new tab's move")
            #expect(farLaidOut == 0, "the \(far.count) tabs out of sight laid their parts out \(farLaidOut) times for the new tab")
        }
    }

    enum SecondKey: String, CaseIterable, CustomTestStringConvertible {
        /// New Tab, then Close Tab 90 ms later: the row scrolls one tab and back.
        case openThenClose
        /// Close Tab, then Reopen Closed Tab 90 ms later.
        case closeThenReopen
        /// New Tab, then the first tab is selected 90 ms later: the row scrolls the tabs that rested into view while
        /// the new tab's scroll still runs.
        case openThenFirstTab

        var testDescription: String { rawValue }
    }

    /// The second key inside the first move: in every tick after it, the tabs inside the clip are edge to edge. A tab
    /// that rested through the first scroll and comes into view in the second takes what the first still owes, as
    /// its neighbours carry it; started from its end place it would stand that far from the tab beside it.
    @Test(arguments: SecondKey.allCases)
    func aSecondKeyInsideTheMoveKeepsTheTabsInSightEdgeToEdge(_ which: SecondKey) throws {
        try TabCloseMotionTests.withMotion(reduce: false) {
            try #require(Motion.tabs.animatesMovement, "SETUP: animation speed is off on this host")
            let rig = try Self.strip(40)
            let strip = rig.strip
            let last = rig.model.tabs[39]
            // The tabs both keys leave in the strip.
            let stayed = Set(rig.model.tabs.dropLast().map(\.id))

            switch which {
            case .openThenClose, .openThenFirstTab: Self.open(TabItem(id: TabID("new"), title: "New tab"), in: rig)
            case .closeThenReopen: Self.closeLast(in: rig)
            }
            try #require(!Self.moving(strip).isEmpty, "the first key started no strip move")
            Self.age(strip, by: 0.09)
            switch which {
            case .openThenClose: Self.closeLast(in: rig)
            case .closeThenReopen: Self.open(last, in: rig)
            case .openThenFirstTab:
                rig.model.selectedID = rig.model.tabs[0].id
                strip.sync(fromModel: true)
                rig.pane.layoutSubtreeIfNeeded()
            }

            let gaps = Self.gaps(in: strip, among: stayed, seconds: 0.4)
            #expect(gaps.isEmpty, "\(which.rawValue): \(gaps.count) places where two tabs in sight are apart: \(gaps.prefix(4))")
            // What that reading rests on: a tab that shows inside the clip in any tick carries every scroll in flight
            // (the strip's scroll probe takes each one), the first key's too.
            let owed = Self.scrollKeys(strip.scrollProbe)
            try #require(!owed.isEmpty, "SETUP: neither key scrolled the row")
            let without = Self.inSight(in: strip, among: stayed, seconds: 0.4).filter { id in
                strip.cells[id].map { !owed.isSubset(of: Self.scrollKeys($0.layer)) } ?? false
            }
            #expect(without.isEmpty, "\(which.rawValue): \(without.count) tabs in sight lack a scroll in flight: \(without.map(\.rawValue).sorted().prefix(6))")
        }
    }
}
