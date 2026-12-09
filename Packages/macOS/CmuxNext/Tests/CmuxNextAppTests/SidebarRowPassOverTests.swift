import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import QuartzCore
import Testing

/// A row that changes its place in the list passes over the rows between its old slot and its new one
/// (`RowMotion.passOver`, `SidebarRowCrossings`). A workspace whose chat's turn changed goes to the top of its list
/// by itself: its row slid through the seven rows above it with both titles drawn in the same pixels, since only
/// the selected row was raised and given a ground for a move. Counted here on the drawn (presentation) layers, frame
/// by frame, for a row that is not selected and goes from eighth to first: the pairs of rows drawn over each other
/// with nothing between them (0), whether the row that moves draws above every row it passes, on an opaque ground,
/// and whether each row's y goes one way to the slot it ends in (one motion). In a see-through window, where no
/// opaque color matches what is behind the rows, the row that moves hides and fades in at its slot.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRowPassOverTests {
    typealias Rig = SidebarGroupFlickerTests
    static let ids = (0..<10).map { WorkspaceID("w\($0)") }
    static let mover = ids[7]
    static let passed = Array(ids[..<7])

    static func sections(_ order: [WorkspaceID]) -> [SidebarSection] {
        [SidebarSection(kind: .machine(Rig.machine), nodes: order.map { .workspace(Rig.ws($0)) })]
    }

    /// One row as drawn in one frame: its y span in the list, its opacity, its fill's opacity (the cover included)
    /// and its place in the list's stack of views.
    struct Drawn {
        var top: CGFloat
        var bottom: CGFloat
        var opacity: Float
        var fill: CGFloat
        var stack: Int

        func overlap(_ other: Drawn) -> CGFloat { min(bottom, other.bottom) - max(top, other.top) }
    }

    static func sample(_ list: SidebarListView, flipped: Bool) -> [WorkspaceID: Drawn] {
        guard let container = list.layer else { return [:] }
        var drawn: [WorkspaceID: Drawn] = [:]
        for id in ids {
            guard let view = list.rowViews[.workspace(id)], let layer = view.layer else { continue }
            let (top, bottom) = Rig.span(layer, in: container, flipped: flipped)
            let shown = Rig.presented(layer)
            drawn[id] = Drawn(top: top, bottom: bottom, opacity: view.isHidden ? 0 : shown.opacity,
                              fill: shown.backgroundColor?.alpha ?? 0, stack: list.subviews.firstIndex { $0 === view } ?? -1)
        }
        return drawn
    }

    /// One run: `selected` is the selected row (among the rows passed, or below them all).
    nonisolated struct Pass: Sendable, CustomTestStringConvertible {
        var selected: Int
        var seeThrough = false
        var testDescription: String {
            "w7 goes to the top, w\(selected) selected\(seeThrough ? " [see-through window]" : "")"
        }

        static let all = [Pass(selected: 9), Pass(selected: 3), Pass(selected: 9, seeThrough: true)]
    }

    @Test(.enabled("needs an awake display and animations on: with none the rows are put at their slots in one step") {
        await SidebarInsertWhileDisplayAsleepTests.animatesHere()
    }, arguments: Pass.all)
    func aRowThatGoesToTheTopPassesOverTheRowsBetween(_ pass: Pass) throws {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = nil }
        // A see-through run tests the window's material: pin Reduce Transparency off so a Mac's own setting cannot make it opaque.
        let reduceTransparency = ReduceTransparency.shared.override
        if pass.seeThrough { ReduceTransparency.shared.override = false }
        defer { ReduceTransparency.shared.override = reduceTransparency }
        let scope = pass.seeThrough ? Rig.seeThroughScope() : nil
        if pass.seeThrough { try #require(scope != nil, "no see-through theme scope") }
        let (model, list, window) = Rig.make(selected: Self.ids[pass.selected], scope: scope)
        defer { withExtendedLifetime(scope) { window.close() } }
        model.sections = Self.sections(Self.ids)
        list.showModelChange(animates: false)
        Rig.step(list)
        let opaque = list.performWithTheme {
            WindowBackdrop.current(list.themeTokens, reduceTransparency: ReduceTransparency.shared.isEnabled).isOpaque
        }
        try #require(opaque != pass.seeThrough, "the window is \(opaque ? "opaque" : "see-through")")
        let second = try #require(list.rowViews[.workspace(Self.ids[1])])
        let secondLayer = try #require(second.layer)
        // Whether the list's layer space runs up (AppKit flips a flipped view's sublayers' geometry for it).
        let flipped = abs(secondLayer.frame.minY - second.frame.minY) > 0.5
        let start = Self.sample(list, flipped: flipped)
        let height = try #require(start[Self.mover].map { $0.bottom - $0.top })
        try #require(start.count == Self.ids.count && height > 1, "rows drawn before the move: \(start.count)")

        // The change: the eighth row is first, as a turn that changed puts its workspace at the top of its list.
        var order = Self.ids
        order.insert(order.remove(at: 7), at: 0)
        model.noteUserIntent()
        model.sections = Self.sections(order)
        list.showModelChange(animates: true)
        list.layoutSubtreeIfNeeded()
        CATransaction.flush()
        var frames = [Self.sample(list, flipped: flipped)]
        for _ in 1...30 {
            Rig.step(list)
            frames.append(Self.sample(list, flipped: flipped))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        Rig.step(list)
        let end = Self.sample(list, flipped: flipped)

        var failures: [String] = []
        // Rows drawn over each other by more than a third of a row, both shown, the one on top with no opaque fill:
        // the title under it shows through its own.
        var doubled: Set<String> = []
        var moved = 0
        for (index, frame) in frames.enumerated() {
            guard let row = frame[Self.mover] else {
                failures.append("frame \(index): the row that moves has no view")
                continue
            }
            if abs(row.top - (start[Self.mover]?.top ?? 0)) > 0.5, abs(row.top - (end[Self.mover]?.top ?? 0)) > 0.5 { moved += 1 }
            for (a, first) in frame where first.opacity > 0.05 {
                for (b, other) in frame where a.rawValue < b.rawValue && other.opacity > 0.05 && first.overlap(other) > height / 3 {
                    let upper = first.stack > other.stack ? first : other
                    if upper.fill < 0.999 { doubled.insert("\(a.rawValue)+\(b.rawValue)") }
                }
            }
            guard !pass.seeThrough else { continue }
            // Over a row by more than its edge (the last 2 points of a move show no title under another).
            for id in Self.passed {
                guard let other = frame[id], row.overlap(other) > 2 else { continue }
                if row.stack < other.stack { failures.append("frame \(index): the row that moves draws under \(id.rawValue)") }
                if row.fill < 0.999 { failures.append("frame \(index): the row that moves is see-through over \(id.rawValue): fill alpha \(row.fill)") }
            }
        }
        if !doubled.isEmpty { failures.append("\(doubled.count) pairs of rows drawn over each other: \(doubled.sorted())") }
        // The move was sampled on its way: a change shown in one step would pass every check above.
        if moved < 3 { failures.append("the row was between its slots in \(moved) of \(frames.count) frames: no move to sample") }

        // One motion: every row goes one way from its slot to the slot it ends in, the row that moves to the first
        // slot and each row it passes to the next one down; the rows below its old slot stay.
        for id in Self.ids {
            guard let from = start[id]?.top, let to = end[id]?.top else {
                failures.append("\(id.rawValue): no view before or after the move")
                continue
            }
            let place = Self.ids.firstIndex(of: id) ?? 0
            let taken = id == Self.mover ? Self.ids[0] : place < 7 ? Self.ids[place + 1] : id
            let slot = start[taken]?.top ?? from
            if abs(to - slot) > 0.5 { failures.append("\(id.rawValue) ends at y \(to), its slot is at \(slot)") }
            var previous = from
            for (index, frame) in frames.enumerated() {
                guard let y = frame[id]?.top else { continue }
                if y < min(from, to) - 0.5 || y > max(from, to) + 0.5 { failures.append("frame \(index): \(id.rawValue) at y \(y), outside \(from) .. \(to)") }
                if (to >= from ? previous - y : y - previous) > 0.5 { failures.append("frame \(index): \(id.rawValue) went back, y \(previous) -> \(y)") }
                previous = y
            }
        }
        // Landed: the row shows, at its own fill again (no cover left on it).
        if let row = end[Self.mover] {
            if row.opacity < 0.99 { failures.append("the row that moved ends at opacity \(row.opacity)") }
            if row.fill > 0.999 { failures.append("the row that moved is still covered after it landed (fill alpha \(row.fill))") }
        }
        for failure in failures.prefix(40) { print("PASSOVERFAIL \(pass.testDescription): \(failure)") }
        print("SidebarRowPassOver \(pass.testDescription): pairs drawn over each other \(doubled.count), frames on the way \(moved), "
            + "row height \(height), failures \(failures.count)")
        #expect(failures.isEmpty, "\(failures.count) failures:\n\(failures.prefix(40).joined(separator: "\n"))")
    }
}
