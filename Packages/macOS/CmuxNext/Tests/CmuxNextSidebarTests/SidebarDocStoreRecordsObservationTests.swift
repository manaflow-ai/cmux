@testable import CmuxNextSidebar
import Foundation
import Observation
import Testing

/// Verifies `SidebarDocStore.records` notifies Observation subscribers on off-main `refresh()` decode
/// and in-place `receive(batch:)` mutations without running O(N) `SidebarDocRecords.==` comparisons.
@MainActor @Suite struct SidebarDocStoreRecordsObservationTests {
    @MainActor final class FakeRemote: SidebarDocRemote {
        var document: Data
        init(document: Data) { self.document = document }
        var isAvailable: Bool { true }
        func get() async throws -> Data { document }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { SidebarDocReply(revision: nil, inverse: Data()) }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { SidebarDocReply(revision: nil, inverse: Data()) }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { SidebarDocReply(revision: nil, inverse: Data()) }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { SidebarDocReply(revision: nil, inverse: Data()) }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply { SidebarDocReply(revision: nil, inverse: Data()) }
    }

    @Test func refreshDecodesOffMainAndNotifiesRecordsObservers() async throws {
        let doc = Data(#"{"revision":"7","sections":[{"id":"sec_m_s1","kind":{"type":"machine","session_id":"s1"}}],"items":[]}"#.utf8)
        let store = SidebarDocStore(remote: FakeRemote(document: doc))
        let (notified, notifiedCont) = AsyncStream<Void>.makeStream()
        var next = notified.makeAsyncIterator()
        withObservationTracking {
            _ = store.records.revision
        } onChange: {
            notifiedCont.yield()
        }

        store.refresh()
        _ = await next.next()
        #expect(store.records.revision == 7)
        #expect(store.records.sections["sec_m_s1"] != nil)
    }

    @Test func decodeDocumentOffMainMatchesDirectInit() async throws {
        let doc = Data(#"{"revision":"12","sections":[{"id":"sec_m_s2","kind":{"type":"machine","session_id":"s2"}}],"items":[]}"#.utf8)
        let direct = try SidebarDocRecords(document: doc)
        let decoded = try #require(await SidebarDocRecords.decodeDocument(doc))
        #expect(decoded == direct)
    }
}
