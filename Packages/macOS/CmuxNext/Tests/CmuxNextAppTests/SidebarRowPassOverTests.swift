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
/// opaque color matches what is behind the rows, nothing hides: every row is drawn in every frame, the row that
/// moves above the rows it passes, each of those clipped to the part it is not over (`SidebarRowPassClip`). Counted
/// there too for the selected row moving, for two rows going to the top in one change, and for a row going to the
/// top in the change that opens a new row: the frames in which a row is not drawn (0), and the pairs of rows drawn
/// in the same pixels (0).
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRowPassOverTests {
    typealias Rig = SidebarGroupFlickerTests
    static let ids = (0..<10).map { WorkspaceID("w\($0)") }
    static let mover = ids[7]
    static let passed = Array(ids[..<7])
    static let created = WorkspaceID("new")

    static func sections(_ order: [WorkspaceID]) -> [SidebarSection] {
        [SidebarSection(kind: .machine(Rig.machine), nodes: order.map { .workspace(Rig.ws($0)) })]
    }

    /// One row as drawn in one frame: its y span in the list, its opacity, its fill's opacity (the cover included),
    /// its place in the list's stack of views and the parts of its span a clip leaves drawn (the whole span with none).
    struct Drawn {
        var top: CGFloat
        var bottom: CGFloat
        var opacity: Float
        var fill: CGFloat
        var stack: Int
        var shown: [(CGFloat, CGFloat)] = []

        func overlap(_ other: Drawn) -> CGFloat { min(bottom, other.bottom) - max(top, other.top) }

        /// The tallest stretch both rows draw in.
        func drawnOverlap(_ other: Drawn) -> CGFloat {
            var most: CGFloat = 0
            for mine in shown {
                for theirs in other.shown { most = max(most, min(mine.1, theirs.1) - max(mine.0, theirs.0)) }
            }
            return most
        }
    }

    /// The parts of `view`'s y span `top ..< bottom` (the list's coordinates) its pass clip leaves drawn now.
    static func shown(_ view: NSView, _ layer: CALayer, top: CGFloat, bottom: CGFloat) -> [(CGFloat, CGFloat)] {
        guard let mask = layer.mask as? CAShapeLayer, mask.name == "cmux.passClip", let path = (mask.presentation() ?? mask).path else {
            return [(top, bottom)]
        }
        // One rectangle a subpath: the y span of its corners, in the row's own (view) coordinates.
        var spans: [(CGFloat, CGFloat)] = []
        var corners: [CGPoint] = []
        func finish() {
            guard let low = corners.map(\.y).min(), let high = corners.map(\.y).max() else { return }
            spans.append((low, high))
            corners = []
        }
        path.applyWithBlock { element in
            switch element.pointee.type {
            case .moveToPoint:
                finish()
                corners.append(view.convertFromLayer(element.pointee.points[0]))
            case .addLineToPoint:
                corners.append(view.convertFromLayer(element.pointee.points[0]))
            default:
                break
            }
        }
        finish()
        return spans.map { (max(top, top + $0.0), min(bottom, top + $0.1)) }.filter { $0.1 - $0.0 > 0.01 }
    }

    static func sample(_ list: SidebarListView, flipped: Bool) -> [WorkspaceID: Drawn] {
        guard let container = list.layer else { return [:] }
        var drawn: [WorkspaceID: Drawn] = [:]
        for id in ids {
            guard let view = list.rowViews[.workspace(id)], let layer = view.layer else { continue }
            let (top, bottom) = Rig.span(layer, in: container, flipped: flipped)
            let shown = Rig.presented(layer)
            drawn[id] = Drawn(top: top, bottom: bottom, opacity: view.isHidden ? 0 : shown.opacity,
                              fill: shown.backgroundColor?.alpha ?? 0, stack: list.subviews.firstIndex { $0 === view } ?? -1,
                              shown: Self.shown(view, layer, top: top, bottom: bottom))
        }
        return drawn
    }

    /// One run: `selected` is the selected row (among the rows passed, below them all, or the row that moves),
    /// `movers` the rows that go to the top, in the order they end in, `creates` a new row opening above them in
    /// the same change.
    nonisolated struct Pass: Sendable, CustomTestStringConvertible {
        var selected: Int
        var seeThrough = false
        var movers = [7]
        var creates = false
        var testDescription: String {
            "\(movers.map { "w\($0)" }.joined(separator: " and ")) to the top\(creates ? " under a new row" : ""), w\(selected) selected"
                + "\(seeThrough ? " [see-through window]" : "")"
        }

        static let all = [Pass(selected: 9), Pass(selected: 3), Pass(selected: 9, seeThrough: true),
                          Pass(selected: 7, seeThrough: true), Pass(selected: 9, seeThrough: true, movers: [7, 8]),
                          Pass(selected: 9, seeThrough: true, creates: true)]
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

        // The change: the eighth row is first, as a turn that changed puts its workspace at the top of its list
        // (with it the ninth, or under a row the same change opens).
        let moving = pass.movers.map { Self.ids[$0] }
        let order = (pass.creates ? [Self.created] : []) + moving + Self.ids.filter { !moving.contains($0) }
        let pitch = (start[Self.ids[1]]?.top ?? 0) - (start[Self.ids[0]]?.top ?? 0)
        try #require(pitch > 1, "the rows are \(pitch) apart before the move")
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
        // See-through: the frames in which a row is not drawn (hidden, or faded for the move).
        var notDrawn: [String: Int] = [:]
        for (index, frame) in frames.enumerated() {
            guard let row = frame[Self.mover] else {
                failures.append("frame \(index): the row that moves has no view")
                continue
            }
            if abs(row.top - (start[Self.mover]?.top ?? 0)) > 0.5, abs(row.top - (end[Self.mover]?.top ?? 0)) > 0.5 { moved += 1 }
            for (a, first) in frame where first.opacity > 0.05 {
                for (b, other) in frame where a.rawValue < b.rawValue && other.opacity > 0.05 && first.drawnOverlap(other) > height / 3 {
                    let upper = first.stack > other.stack ? first : other
                    if upper.fill < 0.999 { doubled.insert("\(a.rawValue)+\(b.rawValue)") }
                }
            }
            if pass.seeThrough {
                for (id, drawn) in frame where drawn.opacity < 0.99 { notDrawn[id.rawValue, default: 0] += 1 }
                for id in Self.passed {
                    guard let other = frame[id], row.overlap(other) > 2, row.stack < other.stack else { continue }
                    failures.append("frame \(index): the row that moves draws under \(id.rawValue)")
                }
                continue
            }
            // Over a row by more than its edge (the last 2 points of a move show no title under another).
            for id in Self.passed {
                guard let other = frame[id], row.overlap(other) > 2 else { continue }
                if row.stack < other.stack { failures.append("frame \(index): the row that moves draws under \(id.rawValue)") }
                if row.fill < 0.999 { failures.append("frame \(index): the row that moves is see-through over \(id.rawValue): fill alpha \(row.fill)") }
            }
        }
        if !doubled.isEmpty { failures.append("\(doubled.count) pairs of rows drawn over each other: \(doubled.sorted())") }
        if !notDrawn.isEmpty {
            failures.append("rows not drawn in a see-through window, frames each of \(frames.count): \(notDrawn.sorted { $0.key < $1.key })")
        }
        // The move was sampled on its way: a change shown in one step would pass every check above. A new row's own
        // motion may put the rows near their slots at once (`sidebar.insertMotion`), so that run is not held to it.
        if moved < 3, !pass.creates { failures.append("the row was between its slots in \(moved) of \(frames.count) frames: no move to sample") }

        // One motion: every row goes one way from its slot to the slot it ends in, the rows that move to the first
        // slots and each row they pass that many slots down; the rows below their old slots stay.
        for id in Self.ids {
            guard let from = start[id]?.top, let to = end[id]?.top else {
                failures.append("\(id.rawValue): no view before or after the move")
                continue
            }
            let slot = (start[Self.ids[0]]?.top ?? 0) + pitch * CGFloat(order.firstIndex(of: id) ?? 0)
            if abs(to - slot) > 0.5 { failures.append("\(id.rawValue) ends at y \(to), its slot is at \(slot)") }
            // A new row's own motion and spring are its own tests' (`SidebarInsertMotion`): that run is held to
            // where the rows end, to every row drawn and to no two in the same pixels.
            if pass.creates { continue }
            var previous = from
            for (index, frame) in frames.enumerated() {
                guard let y = frame[id]?.top else { continue }
                if y < min(from, to) - 0.5 || y > max(from, to) + 0.5 { failures.append("frame \(index): \(id.rawValue) at y \(y), outside \(from) .. \(to)") }
                if (to >= from ? previous - y : y - previous) > 0.5 { failures.append("frame \(index): \(id.rawValue) went back, y \(previous) -> \(y)") }
                previous = y
            }
        }
        // Landed: the row shows, at its own fill again (no cover left on it), and no row is left clipped.
        if let row = end[Self.mover] {
            if row.opacity < 0.99 { failures.append("the row that moved ends at opacity \(row.opacity)") }
            if row.fill > 0.999 { failures.append("the row that moved is still covered after it landed (fill alpha \(row.fill))") }
        }
        let clipped = Self.ids.filter { list.rowViews[.workspace($0)]?.layer?.mask != nil }
        if !clipped.isEmpty { failures.append("rows still clipped after the move: \(clipped.map(\.rawValue))") }
        for failure in failures.prefix(40) { print("PASSOVERFAIL \(pass.testDescription): \(failure)") }
        print("SidebarRowPassOver \(pass.testDescription): pairs drawn over each other \(doubled.count), rows not drawn in some frame "
            + "\(notDrawn.count), frames on the way \(moved), row height \(height), failures \(failures.count)")
        #expect(failures.isEmpty, "\(failures.count) failures:\n\(failures.prefix(40).joined(separator: "\n"))")
    }
}
