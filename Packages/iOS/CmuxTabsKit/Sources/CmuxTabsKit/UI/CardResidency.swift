#if os(iOS)
import Observation
import QuartzCore
import SwiftUI

/// One card's residency: whether its view is in the tree. Each card observes
/// only its own slot, so building or releasing a card re-runs that card,
/// never the grid and the other cards.
@MainActor
@Observable
final class CardSlot {
    var built = false
}

/// Builds grid cards near the screen and releases far ones
/// (`CardResidencyPlan`). Cards on screen are built at once while the grid
/// shows (the zoom lands on real cards, a scroll never shows a blank one);
/// the rest are built one per frame, nearest first, only while the grid
/// rests; a hidden grid builds only its on-screen cards, one per frame.
/// Scrolling never re-runs the grid's body: the offset comes in through
/// `scrolled(to:)` and changes only the slots that flip.
@MainActor
final class CardResidency {
    private var slots: [String: CardSlot] = [:]
    private var ids: [String] = []
    private var layout: OverviewLayout?
    private var offset: CGFloat = 0
    private var visible = false
    private var settled = true
    private let plan = CardResidencyPlan()
    private let clock = FrameClock()
    private var ticking = false
    /// Cards built so far (tests and the rig's log).
    private(set) var builds = 0
    private var building = false { didSet { publishBusy() } }
    /// The offset changed within the last `restFrames` frames: any scroll,
    /// a finger's, a deceleration's or one set from code (which the scroll
    /// phase does not report).
    private var moving = false { didSet { publishBusy() } }
    /// Moving or building ahead.
    private(set) var busy = false
    /// Scrolled by a finger or a deceleration (the scroll phase).
    private var scrolling = false
    /// Whether the grid rests: settled, not scrolling, not moving, nothing
    /// left to build. Sent to `idleSink` on change; never observed by a
    /// view, so a scroll that starts or stops re-runs no body.
    private(set) var idle = false
    /// Receives idle changes (the data source's `overviewIdleChanged`). Set
    /// to a closure that holds the source weakly.
    var idleSink: (Bool) -> Void = { _ in } {
        // A sink installed after the first update hears the current state.
        didSet { if idle { idleSink(true) } }
    }
    private let motionClock = FrameClock()
    private var stillFrames = 0
    /// Frames without an offset change before the grid counts as at rest.
    static let restFrames = 6

    private func publishBusy() {
        let now = building || moving
        guard now != busy else { return }
        busy = now
        publishIdle()
    }

    private func publishIdle() {
        let now = settled && visible && !scrolling && !busy
        guard now != idle else { return }
        idle = now
        idleSink(now)
    }

    func setScrolling(_ scrolling: Bool) {
        self.scrolling = scrolling
        // Stopped: building ahead resumes.
        tick()
        publishIdle()
    }

    func slot(_ id: String) -> CardSlot {
        if let slot = slots[id] { return slot }
        let slot = CardSlot()
        slots[id] = slot
        return slot
    }

    func update(ids: [String], layout: OverviewLayout) {
        self.ids = ids
        self.layout = layout
        let listed = Set(ids)
        for id in slots.keys where !listed.contains(id) { slots[id] = nil }
        reconcile(urgent: visible)
    }

    func scrolled(to offset: CGFloat) {
        guard abs(offset - self.offset) > 0.5 else { return }
        self.offset = offset
        stillFrames = 0
        if !moving {
            moving = true
            motionClock.start { [weak self] _ in
                guard let self else { return false }
                self.stillFrames += 1
                guard self.stillFrames >= Self.restFrames else { return true }
                self.moving = false
                // At rest again: building ahead resumes.
                self.tick()
                return false
            }
        }
        // A card on screen is never shown blank: built in this frame (the
        // grid scrolled to reveal the zooming card, or a fling outran the
        // building ahead).
        reconcile(urgent: visible)
    }

    /// The grid is about to show (or was covered): visible cards are built
    /// now, so the first frame of the zoom shows them; the rest follow.
    func setVisible(_ visible: Bool) {
        self.visible = visible
        reconcile(urgent: visible)
        publishIdle()
    }

    func setSettled(_ settled: Bool) {
        self.settled = settled
        tick()
        publishIdle()
    }

    private func isBuilt(_ index: Int) -> Bool {
        index < ids.count && slots[ids[index]]?.built == true
    }

    private func reconcile(urgent: Bool) {
        guard let layout else { return }
        let step = plan.step(layout: layout, offset: offset, isBuilt: isBuilt)
        for i in step.release where i < ids.count { slots[ids[i]]?.built = false }
        if urgent {
            for i in step.visible where i < ids.count { build(ids[i]) }
        }
        tick()
    }

    private func build(_ id: String) {
        let slot = slot(id)
        guard !slot.built else { return }
        slot.built = true
        builds += 1
    }

    /// One card per frame while there is one to build: the keep band while
    /// the grid is at rest, only the on-screen cards while it is hidden or
    /// zooming (they are ready when it opens; nothing else is built then).
    private func tick() {
        guard !ticking, nextToBuild() != nil else { return }
        ticking = true
        building = true
        clock.start { [weak self] _ in
            guard let self, let id = self.nextToBuild() else {
                self?.ticking = false
                self?.building = false
                return false
            }
            self.build(id)
            return true
        }
    }

    /// The next card to build: ahead of the screen only while the grid rests (shown,
    /// settled, not scrolled by a finger or from code); otherwise only an on-screen one.
    func nextToBuild() -> String? {
        guard let layout else { return nil }
        let step = plan.step(layout: layout, offset: offset, isBuilt: isBuilt)
        let next = visible && settled && !scrolling && !moving ? step.next : step.visible.first
        return next.flatMap { $0 < ids.count ? ids[$0] : nil }
    }
}

/// The grid's values as of its last run, for its cards (`TabOverview.live`, `GridCardContext`).
/// Not observed: a run of the grid that changes only its flags (interactive, the hidden card)
/// re-runs no card, and a card's tap or swipe reads them here when it happens. It holds no copy
/// of the grid's view: the grid's `@State` holds this box.
@MainActor
final class GridCardLive<Source: TabsDataSource> {
    var context: GridCardContext<Source>?
}

/// DIAGNOSTIC: each run of a card's and the grid's body, and what differed from the card's last run.
@MainActor public enum CardDiag {
    public static var start = 0.0
    public static var lines: [String] = []
    private static var last: [String: (GridCardModel, Bool, Color, Color, CGFloat)] = [:]
    public static func reset() { start = CACurrentMediaTime(); lines = [] }
    static var ms: Int { Int(((CACurrentMediaTime() - start) * 1000).rounded()) }
    static func grid(_ what: String) { lines.append("grid@\(ms)\(what)") }
    static func card(_ m: GridCardModel, slot: CardSlot, theme: TabsKitTheme) {
        let id = m.tab.id
        let now = (m, slot.built, theme.colors.label, theme.colors.cardCloseFill, theme.metrics.control)
        defer { last[id] = now }
        guard id == "t1" else { return }
        var why: [String] = []
        if let l = last[id] {
            if l.0 != m { why.append("model"); if l.0.layout != m.layout { why.append("layout") }; if l.0.held != m.held { why.append("held") } }
            if l.1 != now.1 { why.append("built") }
            if l.2 != now.2 || l.3 != now.3 { why.append("theme") }
        } else { why.append("first") }
        lines.append("t1@\(ms)[\(why.joined(separator: "+"))]")
    }
}

/// One grid card: built (`TabOverview.builtCard`) while its slot is built or something holds
/// it, its stand-in otherwise. Equal from one run of the grid to the next unless its model
/// changed: the grid's body runs at a zoom's start, at its arrival and at Done (its flags
/// change), and before this every card's view had new closures, so SwiftUI ran all of them
/// again, 150 bodies with their stand-ins' accessibility for a tap in a 150-tab workspace (the
/// tap's turn was 100 ms there against 50 with 6 tabs). What a card observes (its slot, the
/// swipes, the source's card) and its environment still run it on their own.
struct GridCardView<Source: TabsDataSource>: View, Equatable {
    let model: GridCardModel
    let slot: CardSlot
    let live: GridCardLive<Source>
    /// Read so a theme change runs the card again (it draws with the grid's theme).
    @Environment(\.tabsKitTheme) private var theme

    var body: some View {
        let _ = theme
        let _ = CardDiag.card(model, slot: slot, theme: theme)
        if let context = live.context {
            if slot.built || model.held {
                context.builtCard(model, live: live)
            } else {
                context.standIn(model, live: live)
            }
        }
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model == rhs.model && lhs.slot === rhs.slot && lhs.live === rhs.live
    }
}

/// An unbuilt card's accessibility element: no pixels, no touches. It offers the
/// built card's actions: Open, and Close for a regular card (a pinned one has none).
struct CardStandIn: View {
    var label: String
    var rect: CGRect
    var open: () -> Void
    var close: (() -> Void)?
    /// Select Tabs: whether the card is selected (nil outside the mode); `open` then toggles it.
    var selected: Bool? = nil

    struct Action {
        let name: String
        let run: () -> Void
    }

    var actions: [Action] {
        guard selected == nil else { return [] }
        var actions = [Action(name: "Open", run: open)]
        if let close { actions.append(Action(name: "Close", run: close)) }
        return actions
    }

    var body: some View {
        Color.clear
            .frame(width: rect.width, height: rect.height + OverviewLayout.titleRow)
            .offset(x: rect.minX, y: rect.minY)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel(Text(label))
            .accessibilityValue(selected.map { $0 ? "Selected" : "Not Selected" } ?? "")
            .accessibilityAddTraits(selected == true ? [.isButton, .isSelected] : .isButton)
            .accessibilityActions {
                ForEach(actions, id: \.name) { action in
                    Button(action.name, action: action.run)
                }
            }
            .accessibilityAction(.default, open)
    }
}
#endif
