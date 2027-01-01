@testable import CmuxNextDaemon
@testable import CmuxNextNotifications
import Testing

@MainActor
struct AttentionRingHidesIndexTests {
    private static func makeTab(surface: UInt64, requestHex: String?) -> TabModel {
        let tab = TabModel(TabSnapshot(surface: SurfaceID(rawValue: surface), title: "tab-\(surface)"))
        let attention = TabAttention(reason: "Confirm", atMs: surface * 1_000, requestID: requestHex)
        tab.applyState(SessionStateMirror.TabRecord(attention: attention), progress: nil)
        return tab
    }

    @Test func steadyStateHidesDoNotPruneAndDaemonRestartPrunesOnlyItsMachine() {
        let hides = AttentionRingHides()
        let reqA = String(repeating: "a", count: 32)
        let reqB = String(repeating: "b", count: 32)
        let reqC = String(repeating: "c", count: 32)

        let tabA1 = Self.makeTab(surface: 1, requestHex: reqA)
        let tabA2 = Self.makeTab(surface: 2, requestHex: reqB)
        let tabRemote = Self.makeTab(surface: 3, requestHex: reqC)

        let ownerA1 = NotificationOwnerKey(machine: "local", session: "sess-1", id: "tab-1")
        let ownerA2 = NotificationOwnerKey(machine: "local", session: "sess-1", id: "tab-2")
        let ownerRemote = NotificationOwnerKey(machine: "remote", session: "rem-1", id: "tab-1")

        hides.hide(tabA1, owner: ownerA1)
        hides.hide(tabA2, owner: ownerA2)
        hides.hide(tabRemote, owner: ownerRemote)
        // Re-hiding on the same session never triggers a prune.
        hides.hide(tabA1, owner: ownerA1)

        #expect(hides.sessionPruneCount == 0)
        #expect(hides.isHidden(tabA1, owner: ownerA1))
        #expect(hides.isHidden(tabA2, owner: ownerA2))
        #expect(hides.isHidden(tabRemote, owner: ownerRemote))

        // Local daemon restarts with a new session: local's earlier hides clear, remote stays hidden.
        let ownerA3 = NotificationOwnerKey(machine: "local", session: "sess-2", id: "tab-1")
        hides.hide(tabA1, owner: ownerA3)

        #expect(hides.sessionPruneCount == 1)
        #expect(!hides.isHidden(tabA1, owner: ownerA1))
        #expect(!hides.isHidden(tabA2, owner: ownerA2))
        #expect(hides.isHidden(tabA1, owner: ownerA3))
        #expect(hides.isHidden(tabRemote, owner: ownerRemote))
    }

    @Test func handlesNilPreHandshakeSessionTransitionCleanly() {
        let hides = AttentionRingHides()
        let reqA = String(repeating: "d", count: 32)
        let reqB = String(repeating: "e", count: 32)

        let tab1 = Self.makeTab(surface: 10, requestHex: reqA)
        let tab2 = Self.makeTab(surface: 11, requestHex: reqB)
        let preHandshake = NotificationOwnerKey(machine: "local", session: nil, id: "tab-10")
        let preHandshakeTwo = NotificationOwnerKey(machine: "local", session: nil, id: "tab-11")
        let postHandshake = NotificationOwnerKey(machine: "local", session: "sess-live", id: "tab-10")

        hides.hide(tab1, owner: preHandshake)
        hides.hide(tab2, owner: preHandshakeTwo)
        #expect(hides.sessionPruneCount == 0)
        #expect(hides.isHidden(tab1, owner: preHandshake))
        #expect(hides.isHidden(tab2, owner: preHandshakeTwo))

        // Transitioning from nil session to a real session prunes pre-handshake entries.
        hides.hide(tab1, owner: postHandshake)
        #expect(hides.sessionPruneCount == 1)
        #expect(!hides.isHidden(tab1, owner: preHandshake))
        #expect(!hides.isHidden(tab2, owner: preHandshakeTwo))
        #expect(hides.isHidden(tab1, owner: postHandshake))
    }
}
