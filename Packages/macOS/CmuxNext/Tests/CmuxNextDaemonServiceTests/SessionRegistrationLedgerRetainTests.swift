@testable import CmuxNextDaemonService
import Testing

struct SessionRegistrationLedgerRetainTests {
    @Test func retainSkipsMutationWhenAllSessionsRemainActiveOrLedgerIsEmpty() {
        var ledger = SessionRegistrationLedger<String>()
        ledger.retain(sessions: ["s1", "s2"])
        #expect(ledger.retainMutationCount == 0)

        let token1 = ledger.begin(session: "s1", record: "r1", connection: 1)
        let token2 = ledger.begin(session: "s2", record: "r2", connection: 1)
        #expect(token1 != nil)
        #expect(token2 != nil)
        if let token1 { ledger.succeeded(session: "s1", token: token1) }
        if let token2 { ledger.succeeded(session: "s2", token: token2) }

        // Steady-state refreshes with a superset or exact match do not mutate entries.
        ledger.retain(sessions: ["s1", "s2"])
        ledger.retain(sessions: ["s1", "s2", "s3"])
        #expect(ledger.retainMutationCount == 0)
        #expect(ledger.isRecorded(session: "s1"))
        #expect(ledger.isRecorded(session: "s2"))
    }

    @Test func retainPrunesOnlyMissingSessionsAndAllowsResendingThem() {
        var ledger = SessionRegistrationLedger<String>()
        let token1 = ledger.begin(session: "s1", record: "r1", connection: 1)
        let token2 = ledger.begin(session: "s2", record: "r2", connection: 1)
        if let token1 { ledger.succeeded(session: "s1", token: token1) }
        if let token2 { ledger.succeeded(session: "s2", token: token2) }

        ledger.retain(sessions: ["s1"])
        #expect(ledger.retainMutationCount == 1)
        #expect(ledger.isRecorded(session: "s1"))
        #expect(!ledger.isRecorded(session: "s2"))
        #expect(ledger.begin(session: "s1", record: "r1", connection: 1) == nil)
        #expect(ledger.begin(session: "s2", record: "r2", connection: 1) != nil)

        // Retaining an empty set clears all remaining entries in one pass.
        ledger.retain(sessions: [])
        #expect(ledger.retainMutationCount == 2)
        #expect(!ledger.isRecorded(session: "s1"))
        #expect(!ledger.isRecorded(session: "s2"))

        // Subsequent empty retain on an already-empty ledger is a no-op.
        ledger.retain(sessions: [])
        #expect(ledger.retainMutationCount == 2)
    }
}
