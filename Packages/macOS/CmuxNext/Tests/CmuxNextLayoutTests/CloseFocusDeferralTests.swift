@testable import CmuxNextLayout
import Testing

struct CloseFocusDeferralTests {
    @Test func paneIndexedClosedGenerationsSupportRememberTakeRekeyAndPrune() {
        var deferral = CloseFocusDeferral()
        let p1 = PaneID("p1")
        let p2 = PaneID("p2")
        let tx1 = LayoutTransactionID("tx-1")
        let tx2 = LayoutTransactionID("tx-2")
        let tx3 = LayoutTransactionID("tx-3")

        let close1 = PendingPaneClose(pane: p1, successor: p2, transaction: tx1)
        let close1Replacement = PendingPaneClose(pane: p1, successor: p2, transaction: tx2)
        let close2 = PendingPaneClose(pane: p2, successor: nil, transaction: tx3)

        // Remembering a second close for the same pane overwrites the earlier transaction in O(1).
        deferral.rememberClosed(close1, generation: 10)
        deferral.rememberClosed(close1Replacement, generation: 20)
        #expect(deferral.takeClosed(close1) == nil)
        #expect(deferral.takeClosed(close1Replacement) == 20)
        #expect(deferral.takeClosed(close1Replacement) == nil)

        // Rekey transfers generation when oldTransaction matches and ignores mismatches.
        deferral.rememberClosed(close1, generation: 30)
        deferral.rememberClosed(close2, generation: 40)
        deferral.rekeyClosed(from: tx3, to: close1Replacement) // mismatch -> no-op
        #expect(deferral.takeClosed(close1Replacement) == nil)
        deferral.rekeyClosed(from: tx1, to: close1Replacement) // matches -> rekeyed

        // Prune keeps matching holds (zero-realloc when unchanged) and drops mismatched/missing ones.
        let holdsAll: [PaneID: PaneCloseHold] = [
            p1: PaneCloseHold(transaction: tx2, sequence: 1),
            p2: PaneCloseHold(transaction: tx3, sequence: 2),
        ]
        deferral.prune(holdsAll)
        deferral.prune([p1: PaneCloseHold(transaction: tx2, sequence: 1)])
        #expect(deferral.takeClosed(close2) == nil)
        #expect(deferral.takeClosed(close1Replacement) == 30)
    }
}
