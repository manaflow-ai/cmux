import CmuxConversationCore
import Foundation
import Testing
@testable import CmuxMobileChief

/// Aziz, 2026-12-18: back in the app after a minute away, the conversation jumped to the bottom and
/// the keyboard went down as the link to the Mac came back. The new link's backend made a new store,
/// and the Chief screen, drawn per store (`.id(ObjectIdentifier(session.store))`), was rebuilt. The
/// same Chief on a new backend keeps its store now (``ConversationStore/rebind(to:)``); another Chief
/// still gets a store of its own.
@MainActor
@Suite struct ChiefRelinkKeepsStoreTests {
    @Test func theSameChiefOnANewBackendKeepsItsStore() {
        let session = ChiefSession(backend: ChiefOfflineBackend())
        session.macID = "mac-a"
        let store = ObjectIdentifier(session.store)
        // The link dropped (offline on that Mac), then came back.
        session.use(ChiefOfflineBackend(waitsForLink: true))
        #expect(ObjectIdentifier(session.store) == store, "the link going down keeps the store")
        session.use(ChiefOfflineBackend(waitsForLink: true))
        #expect(ObjectIdentifier(session.store) == store, "the link coming back keeps the store")
    }

    @Test func anotherChiefGetsAStoreOfItsOwn() {
        let session = ChiefSession(backend: ChiefOfflineBackend())
        session.macID = "mac-a"
        let store = ObjectIdentifier(session.store)
        session.use(ChiefOfflineBackend(waitsForLink: true), identity: ChiefIdentity(chiefID: "agent_other", title: "Other", avatar: "O"))
        #expect(ObjectIdentifier(session.store) != store, "another Chief's conversation is not drawn on this one's rows")
    }

    @Test func noKnownChiefGetsANewStore() {
        // No Mac named: nothing says the next backend is the same Chief.
        let session = ChiefSession(backend: ChiefOfflineBackend())
        let store = ObjectIdentifier(session.store)
        session.use(ChiefOfflineBackend())
        #expect(ObjectIdentifier(session.store) != store)
    }
}
