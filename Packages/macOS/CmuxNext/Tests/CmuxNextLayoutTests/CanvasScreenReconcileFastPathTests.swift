import CmuxNextLayout
import CoreGraphics
import Testing

struct CanvasScreenReconcileFastPathTests {
    @Test func initOrderDeduplicatesUnknownsAndPreservesExplicitOrder() {
        let p1 = PaneID("p1")
        let p2 = PaneID("p2")
        let p3 = PaneID("p3")
        let p4 = PaneID("p4")
        let rect = CGRect(x: 0, y: 0, width: 300, height: 200)

        let canvas = CanvasScreen(
            frames: [p1: rect, p2: rect, p3: rect, p4: rect],
            order: [p3, PaneID("gone"), p1]
        )
        #expect(canvas.order == [p3, p1, p2, p4])
    }

    @Test func reconcileNoOpReturnsFalseAndBatchAdditionAvoidsOverlaps() {
        let p1 = PaneID("p1")
        let p2 = PaneID("p2")
        let p3 = PaneID("p3")
        let p4 = PaneID("p4")
        let rect = CGRect(x: 40, y: 40, width: 400, height: 300)

        var canvas = CanvasScreen(frames: [p1: rect, p2: CGRect(x: 460, y: 40, width: 400, height: 300)], order: [p1, p2])

        // Same pane set returns false and preserves frames and stacking order.
        #expect(!canvas.reconcile(panes: [p2, p1], anchor: p1))
        #expect(canvas.order == [p1, p2])

        // Removing p2 and adding p3, p4 places both new panes without overlapping existing frames.
        #expect(canvas.reconcile(panes: [p1, p3, p4], anchor: p1))
        #expect(canvas.order == [p1, p3, p4])
        #expect(canvas.frames[p2] == nil)
        let f1 = canvas.frames[p1] ?? .zero
        let f3 = canvas.frames[p3] ?? .zero
        let f4 = canvas.frames[p4] ?? .zero
        #expect(!f1.intersects(f3))
        #expect(!f1.intersects(f4))
        #expect(!f3.intersects(f4))
    }
}
