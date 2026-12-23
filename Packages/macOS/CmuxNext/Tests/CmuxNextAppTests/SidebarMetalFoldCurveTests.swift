import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// The Metal rows move as the row views do, frame for frame: a fold, an unfold, an insert and a removal run on two
/// lists, one drawing with its row views and one with Metal. The row views' clock is frozen at the change (the list's
/// layer at speed 0, so every spring the change adds begins at that instant) and stepped by `timeOffset`; each row's
/// presented frame, opacity and fold mask give the part of it drawn. The Metal list's frame for the same instant after
/// its own begin gives each row's origin, opacity and clip. Every row on screen must agree within half a device pixel
/// and 1/255 of opacity at every 120 Hz frame of the first 0.3 s. Prints `METALFOLDCURVE` per case with the worst.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalFoldCurveTests {
    typealias Run = SidebarMetalDragParityTests.Run
    /// One row as drawn: the part of it shown (list coordinates, within the clip) and its opacity.
    struct Drawn { var rect: CGRect; var opacity: Double }
    typealias Frames = [[String: Drawn]]

    static let times = (0...36).map { Double($0) / 120 }

    @Test func aFoldMovesAsTheRowViewsDo() throws {
        try Self.compare("fold") { run in Self.fold("g", collapsed: true, in: run) }
    }

    @Test func anUnfoldMovesAsTheRowViewsDo() throws {
        try Self.compare("unfold") { run in Self.fold("c", collapsed: false, in: run) }
    }

    @Test func anInsertMovesAsTheRowViewsDo() throws {
        try Self.compare("insert") { run in
            var nodes = Run.fixture(loose: 12)
            nodes.insert(.workspace(SidebarWorkspace(id: WorkspaceID("n1"), title: "n1")), at: 2)
            Self.show(nodes, in: run)
        }
    }

    @Test func aRemovalMovesAsTheRowViewsDo() throws {
        try Self.compare("remove") { run in
            let nodes = Run.fixture(loose: 12).filter { if case let .workspace(ws) = $0 { ws.id != WorkspaceID("w2") } else { true } }
            Self.show(nodes, in: run)
        }
    }

    /// Folds group `id` as a click on its header does: the user's own change, spliced in place (`foldGroup`).
    static func fold(_ id: String, collapsed: Bool, in run: Run) {
        run.list.model.noteUserIntent()
        _ = run.list.model.setGroupCollapsed(GroupID(id), collapsed)
    }

    /// Sets the model's rows to `nodes` and shows them on the list's spring, as a change the user asked for.
    static func show(_ nodes: [SidebarNode], in run: Run) {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        run.list.model.noteUserIntent()
        run.list.model.setSections([SidebarSection(kind: .machine(machine), nodes: nodes)])
        run.list.reload(animated: true)
    }

    /// Whether this run asked for a screen (`cmux-ci run --display` sets `CMUX_CI_DISPLAY_ROUTED`): a motion or parity
    /// check that cannot run there fails instead of passing with nothing compared (verifier pass 1, item 7).
    nonisolated static var displayRequired: Bool {
        ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" }
    }

    /// `change` on the row views and on the Metal list, compared frame by frame.
    static func compare(_ name: String, _ change: (Run) throws -> Void) throws {
        let reduce = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = reduce }
        let old = Run(metal: false, height: 400, nodes: Run.fixture(loose: 12))
        defer { old.close() }
        guard old.window.screen != nil else {
            // With no screen the row views never animate (`Motion.canAnimate`): nothing to compare against.
            print("METALFOLDCURVE \(name) skipped: the window has no screen, the row views do not animate")
            // A step that asked for a screen (`cmux-ci run --display`) is the evidence: there a skip is a failure.
            if Self.displayRequired { Issue.record("\(name): the display step's window has no screen") }
            return
        }
        let views = try rowViewFrames(old, change)
        let metal = Run(metal: true, height: 400, nodes: Run.fixture(loose: 12))
        defer { metal.close() }
        let drawn = try metalFrames(metal, change)
        let scale = old.window.backingScaleFactor
        var worstY = 0.0, worstOpacity = 0.0, worstAt = "", compared = 0
        for (index, t) in times.enumerated() {
            let a = views[index], b = drawn[index]
            for id in Set(a.keys).union(b.keys) {
                let one = a[id] ?? Drawn(rect: .null, opacity: 0), other = b[id] ?? Drawn(rect: .null, opacity: 0)
                let dy: Double
                if one.rect.isNull || other.rect.isNull {
                    dy = Double(max(one.rect.isNull ? 0 : one.rect.height, other.rect.isNull ? 0 : other.rect.height))
                } else {
                    dy = Double(max(abs(one.rect.minY - other.rect.minY), abs(one.rect.maxY - other.rect.maxY)))
                }
                let dOpacity = abs(one.opacity - other.opacity)
                if dy > worstY { (worstY, worstAt) = (dy, "\(id)@\(Int((t * 1_000).rounded()))ms y") }
                if dOpacity > worstOpacity {
                    worstOpacity = dOpacity
                    if dy <= worstY { worstAt = "\(id)@\(Int((t * 1_000).rounded()))ms opacity" }
                }
            }
            compared += Set(a.keys).union(b.keys).count
        }
        print("METALFOLDCURVE \(name) frames=\(times.count) rowFrames=\(compared) worstY=\(String(format: "%.3f", worstY))pt "
              + "worstOpacity=\(String(format: "%.4f", worstOpacity)) at \(worstAt) scale=\(scale)")
        #expect(worstY <= 0.5 / Double(scale), "\(name): a Metal row is \(worstY) pt from its row view (\(worstAt))")
        #expect(worstOpacity <= 1.0 / 255, "\(name): a Metal row's opacity is \(worstOpacity) from its row view's (\(worstAt))")
    }

    // MARK: The row views

    /// The row views at each of `times` after `change`, on the list's frozen clock.
    static func rowViewFrames(_ run: Run, _ change: (Run) throws -> Void) throws -> Frames {
        let list = run.list
        run.window.displayIfNeeded()
        CATransaction.flush()
        let root = try #require(list.layer, "the list has no layer")
        let start = root.convertTime(CACurrentMediaTime(), from: nil)
        func freeze(at time: CFTimeInterval) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.speed = 0
            root.timeOffset = time
            CATransaction.commit()
            CATransaction.flush()
        }
        freeze(at: start)
        try change(run)
        list.layoutSubtreeIfNeeded()
        CATransaction.flush()
        let visible = run.scroll.contentView.bounds
        return times.map { t in
            freeze(at: start + t)
            var rows: [String: Drawn] = [:]
            for case let view as SidebarRowView in list.subviews where !view.isHidden {
                guard let layer = view.layer else { continue }
                let shown = layer.presentation() ?? layer
                var rect = list.convertFromLayer(shown.frame)
                // A fold's mask (`clipFold`): the masked rows stand still, so the view's own geometry converts it.
                if let mask = layer.mask {
                    let masked = mask.presentation() ?? mask
                    rect = rect.intersection(list.convert(view.convertFromLayer(masked.frame), from: view))
                }
                rect = rect.intersection(visible)
                let opacity = Double(shown.opacity)
                guard !rect.isNull, rect.height > 0.01, opacity > 0.002 else { continue }
                rows[SidebarMetalRow.id(view.key)] = Drawn(rect: rect, opacity: opacity)
            }
            return rows
        }
    }

    // MARK: The Metal list

    /// The Metal list's frames at each of `times` after its begin for `change`.
    static func metalFrames(_ run: Run, _ change: (Run) throws -> Void) throws -> Frames {
        let metal = try #require(run.list.metal, "the Metal list did not attach")
        let engine = metal.view.engine
        metal.flush()
        // A frame drawn before the change: the rows it drew are the ones that move or leave.
        _ = engine.frame(at: max(engine.now, CACurrentMediaTime()))
        var rowFrames: [String: CGRect] = [:]
        func note() {
            for item in engine.items { if let row = item.row.content(as: SidebarMetalRow.self) { rowFrames[item.row.id] = row.frame } }
        }
        note()
        try change(run)
        // The turn's end, without running the run loop: no display link tick moves the engine's clock on.
        metal.flush()
        note()
        let begin = try #require(metal.change.lastBegin, "the Metal list took no begin time")
        let visible = run.scroll.contentView.bounds
        return times.map { t in
            let frame = engine.frame(at: begin + t)
            var rows: [String: Drawn] = [:]
            for row in frame.rows {
                guard let own = rowFrames[row.id] else { continue }
                // The row view's frame within the Metal row (its slot), in list coordinates.
                var rect = own.offsetBy(dx: 0, dy: row.origin.y + CGFloat(frame.offset))
                if let clip = row.clip { rect = rect.intersection(clip.offsetBy(dx: 0, dy: CGFloat(frame.offset))) }
                rect = rect.intersection(visible)
                let opacity = Double(row.opacity)
                guard !rect.isNull, rect.height > 0.01, opacity > 0.002 else { continue }
                // A row and its own ghost (a fold turned mid-flight): the one drawn more.
                if let other = rows[row.id], other.opacity >= opacity { continue }
                rows[row.id] = Drawn(rect: rect, opacity: opacity)
            }
            return rows
        }
    }
}
