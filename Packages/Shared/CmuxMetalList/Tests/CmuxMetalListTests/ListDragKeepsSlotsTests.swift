import CoreGraphics
import Testing
@testable import CmuxMetalListCore

/// `dragKeepsSlots`: the phone's UIKit list drags with an unspecified intent, so its rows hold still, the lifted
/// row's slot stays empty, and the place under the finger is read on that still layout.
@Suite struct ListDragKeepsSlotsTests {
    /// Applies the reordered snapshot the moment the drop lands, unanimated, as the phone's host does.
    final class DropsWithoutAnimation: ListDragDelegate {
        weak var engine: ListLayoutEngine?
        var after: ListSnapshot?
        var dropped: ListDropTarget?
        /// Set: the drop lands the row inside this row (a drop into a folded group), before the apply.
        var landsInto: (id: String, insetX: Double, insetY: Double)?
        func listPerformDrop(_ row: ListRow, at target: ListDropTarget) {
            dropped = target
            if let landsInto { engine?.landDroppedRow(into: landsInto.id, insetX: landsInto.insetX, insetY: landsInto.insetY) }
            if let after { engine?.apply(after, animated: false) }
        }
    }

    func snapshot(_ a: [String], _ b: [String]) -> ListSnapshot {
        func row(_ id: String) -> ListRow { ListRow(id: id, content: id) }
        return ListSnapshot(sections: [
            ListSection(id: "A", header: ListRow(id: "hA", kind: 1, content: "A", acceptsInto: true), rows: a.map(row)),
            ListSection(id: "B", header: ListRow(id: "hB", kind: 1, content: "B", acceptsInto: true), rows: b.map(row)),
            ListSection(id: "loose", rows: [row("l0")]),
        ])
    }

    @MainActor func engine(_ delegate: DropsWithoutAnimation, motion: ListMotion) -> ListLayoutEngine {
        let engine = ListLayoutEngine(presenter: ListDragTests.FixedPresenter(), motion: motion)
        engine.backgroundLayout = false
        engine.dragKeepsSlots = true
        engine.dragDelegate = delegate
        delegate.engine = engine
        engine.setViewport(width: 200, height: 1_000, scale: 2)
        engine.apply(snapshot(["a0", "a1", "a2"], ["b0", "b1"]), animated: false)
        _ = engine.frame(at: 1)
        return engine
    }

    @MainActor @Test func rowsHoldStillAndTheFingerPicksTheSlot() {
        let delegate = DropsWithoutAnimation()
        let engine = engine(delegate, motion: .none)
        // Rows are 40 pt: hA 0, a0 40, a1 80, a2 120, hB 160, b0 200, b1 240, l0 280.
        #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60)))
        // The finger over b0's lower half, read on the still layout (the Mac's gap mode would read 230 + 40).
        let target = engine.moveDrag(to: CGPoint(x: 50, y: 230))
        #expect(target?.proposal == ListDropProposal(rowID: "b0", region: .after))
        #expect(target?.sectionID == "B")
        #expect(target?.insertionIndex == 5)
        let frame = engine.frame(at: 2)
        let still = frame.rows.filter { !$0.isLifted }
        // Nobody moved up into a0's slot or down to open a gap; a0's own slot is empty.
        #expect(still.first { $0.id == "a1" }?.origin.y == 80)
        #expect(still.first { $0.id == "b1" }?.origin.y == 240)
        #expect(!still.contains { $0.id == "a0" })
        #expect(!still.contains { $0.origin.y == 40 })
        #expect(frame.rows.first { $0.isLifted }?.id == "a0")
        engine.endDrag(drop: false)
    }

    /// A drop into a folded group: the snapshot no longer has the row, and it shrinks into the header's middle third
    /// and fades, as a collection view's `drop(_:intoItemAt:rect:)` lands its preview (it was gone in the drop's
    /// frame before `landDroppedRow`).
    @MainActor @Test func aRowDroppedIntoAFoldedGroupShrinksIntoItsHeaderAndGoes() {
        let delegate = DropsWithoutAnimation()
        let engine = engine(delegate, motion: .default)
        #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60)))
        // Over hB's middle (160 to 200): into it.
        #expect(engine.moveDrag(to: CGPoint(x: 50, y: 180))?.intoRowID == "hB")
        let held = engine.frame(at: 3)
        let lifted = held.rows.first { $0.isLifted }
        #expect(lifted != nil)
        let startY = Double(lifted?.origin.y ?? 0)
        delegate.after = snapshot(["a1", "a2"], ["b0", "b1"])
        delegate.landsInto = ("hB", 200.0 / 3, 4)
        engine.endDrag(drop: true)
        // After the apply hB sits at 120 (40 tall): its middle third is 66.7 to 133.3 by 124 to 156, centre y 140;
        // the 200 by 40 row fits at a third.
        let first = engine.frame(at: 3.001).rows.first { $0.id == "a0" }
        #expect(first != nil, "the dropped row is still drawn in the drop's frame")
        #expect(first.map { abs(Double($0.origin.y) - startY) < 2 } == true, "from where it was held")
        // The data path's own model of the move follows, unanimated: the landing flies on (at 1d8ad998 it cleared it).
        engine.apply(snapshot(["a1", "a2"], ["b0", "b1", "b2"]), animated: false)
        #expect(engine.frame(at: 3.05).rows.contains { $0.id == "a0" }, "the landing outlives the next apply")
        let mid = engine.frame(at: 3.15).rows.first { $0.id == "a0" }
        let midCentre = mid.map { Double($0.origin.y) + 20 } ?? -1
        #expect(mid.map { $0.scale < 0.95 && $0.scale > 1.0 / 3 } == true, "shrinking: \(String(describing: mid?.scale))")
        #expect(midCentre < startY + 20 && midCentre > 140, "on its way to the header's middle: \(midCentre)")
        // Over every row, as lifted, opaque and with the lift's shadow, as the collection view's drop preview (at
        // f12c7d8f it faded under the rows and the header's text showed through it).
        let midFrame = engine.frame(at: 3.15)
        #expect(midFrame.rows.last?.id == "a0", "drawn over every row")
        #expect(mid.map { $0.isLifted && $0.opacity == 1 && $0.under.contains { $0.kind == .shadow } } == true,
                "opaque, lifted, with its shadow")
        // Frames as a display link draws them (a step advances motion by at most 0.1 s).
        var time = 3.15, last = engine.frame(at: time)
        while time < 5 {
            time += 1.0 / 60
            last = engine.frame(at: time)
        }
        #expect(!last.rows.contains { $0.id == "a0" }, "gone once landed")
    }

    /// A drag the system's menu preview already lifted shows lifted at once, with no lift of its own to settle.
    @MainActor @Test func aRowAlreadyLiftedShowsLiftedAtOnce() {
        let delegate = DropsWithoutAnimation()
        let engine = engine(delegate, motion: .default)
        #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60), alreadyLifted: true))
        let first = engine.frame(at: 1.001).rows.first { $0.isLifted }
        #expect(first?.scale == ListMotion.default.liftScale, "lifted in its first frame")
        let later = engine.frame(at: 1.1).rows.first { $0.isLifted }
        #expect(later?.scale == ListMotion.default.liftScale, "and nothing settles after")
        engine.endDrag(drop: false)
        // Without it the lift runs (the Mac's, and any lift the system did not show).
        #expect(engine.beginDrag(rowID: "a1", at: CGPoint(x: 50, y: 100)))
        let lifting = engine.frame(at: 1.12).rows.first { $0.isLifted }
        #expect((lifting?.scale ?? 0) < ListMotion.default.liftScale)
        engine.endDrag(drop: false)
    }

    /// `dragSourceOpacity`: the lifted row's own slot shows the row dimmed, as the phone's UIKit list keeps its drag
    /// source's cell at half opacity (the parity run's video at 69ac7ef7: the Metal list left the slot empty).
    /// A row under its context menu preview keeps its slot and its frame row at opacity 0 (the preview stands in for
    /// it, as a collection view hides the cell), and comes back whole when the preview goes.
    @MainActor @Test func aRowUnderItsMenuPreviewIsDrawnClear() {
        let engine = engine(DropsWithoutAnimation(), motion: .none)
        engine.previewedRows = ["a1"]
        var frame = engine.frame(at: 2)
        #expect(frame.rows.first { $0.id == "a1" }?.opacity == 0, "the preview stands in for the row")
        #expect(frame.rows.first { $0.id == "a1" }?.origin.y == 80, "its slot is kept")
        #expect(frame.rows.first { $0.id == "a2" }?.opacity == 1)
        engine.previewedRows = []
        frame = engine.frame(at: 3)
        #expect(frame.rows.first { $0.id == "a1" }?.opacity == 1)
    }

    /// A previewed row's ghosts (the copy fading out where an apply took the row from) are clear too: the phone's
    /// dropped row, under the system's drop preview, showed a faint copy in its slot above the landing card (the
    /// within-group clip at f6e38116), where a collection view's slot is empty until the preview lands. Both motions:
    /// the FLIP fade and the additive track.
    @MainActor @Test func aPreviewedRowLeavesNoGhost() {
        for additive in [false, true] {
            var motion = ListMotion.default
            motion.additive = additive
            func ghostOpacity(previewed: Bool) -> CGFloat? {
                let engine = engine(DropsWithoutAnimation(), motion: motion)
                if previewed { engine.previewedRows = ["a1"] }
                engine.apply(snapshot(["a0", "a2"], ["b0", "b1"]), animated: true)
                return engine.frame(at: 1.05).rows.filter { $0.id == "a1" }.map(\.opacity).max()
            }
            #expect((ghostOpacity(previewed: false) ?? 0) > 0.05, "additive \(additive): an apply that drops a row leaves a ghost")
            #expect((ghostOpacity(previewed: true) ?? 0) == 0, "additive \(additive): a previewed row's ghost is clear")
        }
    }

    @MainActor @Test func theSourceSlotShowsTheRowDimmed() {
        let delegate = DropsWithoutAnimation()
        let engine = engine(delegate, motion: .none)
        engine.dragSourceOpacity = 0.5
        #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60)))
        _ = engine.moveDrag(to: CGPoint(x: 50, y: 230))
        let frame = engine.frame(at: 2)
        let source = frame.rows.filter { $0.id == "a0" && !$0.isLifted }
        #expect(source.count == 1)
        #expect(source.first?.origin.y == 40)
        #expect(source.first?.opacity == 0.5)
        #expect(frame.rows.first { $0.isLifted }?.id == "a0")
        engine.endDrag(drop: false)
        // Once the drag ends the row is drawn whole again, once.
        let after = engine.frame(at: 3).rows.filter { $0.id == "a0" }
        #expect(after.count == 1 && after.first?.opacity == 1)
    }

    @MainActor @Test func overItsOwnSlotTheHalvesNameTheRowsAroundIt() {
        let delegate = DropsWithoutAnimation()
        let engine = engine(delegate, motion: .none)
        #expect(engine.beginDrag(rowID: "a1", at: CGPoint(x: 50, y: 100)))
        // a1's slot is 80...120. Upper half: after a0; lower half: before a2. Both put it back where it was.
        var target = engine.moveDrag(to: CGPoint(x: 50, y: 90))
        #expect(target?.proposal == ListDropProposal(rowID: "a0", region: .after))
        #expect(target?.insertionIndex == 2)
        target = engine.moveDrag(to: CGPoint(x: 50, y: 112))
        #expect(target?.proposal == ListDropProposal(rowID: "a2", region: .before))
        #expect(target?.insertionIndex == 2)
        engine.endDrag(drop: false)
    }

    @MainActor @Test func anUnanimatedDropStillFliesTheRowIntoItsSlot() {
        let delegate = DropsWithoutAnimation()
        delegate.after = snapshot(["a1", "a2"], ["b0", "a0", "b1"])
        let engine = engine(delegate, motion: .default)
        #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60)))
        _ = engine.moveDrag(to: CGPoint(x: 50, y: 230))
        _ = engine.frame(at: 2)
        engine.endDrag(drop: true)
        #expect(delegate.dropped?.insertionIndex == 5)
        #expect(!engine.isDragging)
        // After the drop a0's slot is 200 (hA a1 a2 hB b0 a0); it was let go at 210 (finger 230, held 20 pt down).
        let first = engine.frame(at: 2.008)
        let flying = first.rows.first { $0.id == "a0" }
        #expect((flying?.origin.y ?? 0) > 200.5)
        // The other rows took their places at once.
        #expect(first.rows.first { $0.id == "a1" }?.origin.y == 40)
        #expect(first.rows.first { $0.id == "b1" }?.origin.y == 240)
        // Frames as a display link draws them (a spring steps at most 0.1 s a frame).
        var settled = first
        for tick in 1...120 { settled = engine.frame(at: 2.008 + Double(tick) / 60) }
        #expect(abs((settled.rows.first { $0.id == "a0" }?.origin.y ?? 0) - 200) < 0.01)
    }

    /// The system draws the lifted row (iOS's drag preview, moved by the render server): the engine draws none while
    /// dragging, no flight into the slot on a drop or back on a cancel, and no landing into a folded group, whose box
    /// it gives the host. Drawn by the engine on the main thread, the lifted row stood still whenever the main thread
    /// was held mid-drag (the parity clips at d6ef20ba and 6816e940).
    @MainActor @Test func aSystemDrawnLiftLeavesTheEngineOnlyTheRows() {
        let delegate = DropsWithoutAnimation()
        delegate.after = snapshot(["a1", "a2"], ["b0", "a0", "b1"])
        let engine = engine(delegate, motion: .default)
        engine.dragPreviewIsSystems = true
        engine.dragSourceOpacity = 0.5
        #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60), alreadyLifted: true))
        _ = engine.moveDrag(to: CGPoint(x: 50, y: 230))
        let held = engine.frame(at: 2)
        #expect(!held.rows.contains { $0.isLifted }, "no lifted row of the engine's")
        #expect(held.rows.first { $0.id == "a0" }.map { $0.origin.y == 40 && $0.opacity == 0.5 } == true,
                "the source slot still shows the row dimmed")
        engine.endDrag(drop: true)
        // After the drop a0's slot is 200: it is there in the drop's first frame (the system's preview flies in).
        let first = engine.frame(at: 2.008)
        #expect(first.rows.first { $0.id == "a0" }?.origin.y == 200)
        #expect(!first.rows.contains { $0.isLifted })

        // Into a folded group: the box is the host's to land the system's preview in; no ghost of the engine's.
        let folding = DropsWithoutAnimation()
        folding.after = snapshot(["a1", "a2"], ["b0", "b1"])
        folding.landsInto = ("hB", 200.0 / 3, 4)
        let into = self.engine(folding, motion: .default)
        into.dragPreviewIsSystems = true
        #expect(into.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60), alreadyLifted: true))
        #expect(into.moveDrag(to: CGPoint(x: 50, y: 180))?.intoRowID == "hB")
        into.endDrag(drop: true)
        #expect(into.droppedLanding.map { $0.rowID == "a0" && $0.into == "hB" && $0.insetY == 4 } == true)
        #expect(!into.frame(at: 3.05).rows.contains { $0.id == "a0" }, "no landing row of the engine's")

        // A cancel: no flight back; the source is just the row again.
        let cancelling = self.engine(DropsWithoutAnimation(), motion: .default)
        cancelling.dragPreviewIsSystems = true
        #expect(cancelling.beginDrag(rowID: "a1", at: CGPoint(x: 50, y: 100), alreadyLifted: true))
        _ = cancelling.moveDrag(to: CGPoint(x: 50, y: 250))
        _ = cancelling.frame(at: 2)
        cancelling.endDrag(drop: false)
        let back = cancelling.frame(at: 2.008).rows.first { $0.id == "a1" }
        #expect(back.map { $0.origin.y == 80 && !$0.isLifted && $0.opacity == 1 } == true)
    }

    @MainActor @Test func reducedMotionDropsInPlace() {
        let delegate = DropsWithoutAnimation()
        delegate.after = snapshot(["a1", "a2"], ["b0", "a0", "b1"])
        var motion = ListMotion.default
        motion.reduced = true
        let engine = engine(delegate, motion: motion)
        #expect(engine.beginDrag(rowID: "a0", at: CGPoint(x: 50, y: 60)))
        _ = engine.moveDrag(to: CGPoint(x: 50, y: 230))
        _ = engine.frame(at: 2)
        engine.endDrag(drop: true)
        #expect(engine.frame(at: 2.008).rows.first { $0.id == "a0" }?.origin.y == 200)
    }

    @MainActor @Test func theHostsMarkStaysWithTheContentApartFromTheRowsHighlights() {
        let delegate = DropsWithoutAnimation()
        let engine = engine(delegate, motion: .none)
        engine.setViewport(width: 200, height: 100, scale: 2)
        let line = ListHighlight(frame: CGRect(x: 20, y: 198.5, width: 160, height: 3), fill: ListColor(r: 0, g: 0.5, b: 1, a: 1),
                                 radius: 1.5)
        engine.contentMark = line
        var frame = engine.frame(at: 2)
        // The mark draws over the rows in place (ListHostMarkTests), not with the highlights under them.
        #expect(frame.marks.map(\.highlight.frame.minY) == [198.5])
        #expect(frame.marks.first?.kind == .dropTarget)
        #expect(frame.highlights.isEmpty)
        engine.setOffset(100)
        frame = engine.frame(at: 3)
        #expect(frame.marks.first?.highlight.frame.minY == 98.5)
        engine.contentMark = nil
        #expect(engine.frame(at: 4).marks.isEmpty)
    }
}
