#if os(iOS) && canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct RelayColdOpenRaceTests {
    private static let call = RelayColdOpenCall(surface: "chat-list", path: "/held")
    private static let opened = RelayColdOpen(
        surface: "chat-list",
        answer: CatchUpAnswer(tree: nil, workspacesJson: nil,
                              chatListJson: #"{"sessions":[]}"#, chats: [], cut: []),
        asOfMs: 1_700_000_000_000,
        epoch: 1,
        seq: 1
    )

    private func coordinator() throws -> LiveCoordinator {
        let tests = MacRemovalTests()
        return try tests.coordinator(store: tests.emptyStore())
    }

    private func enableRelayCatchUp() {
        UserDefaults.standard.set(true, forKey: RelayCatchUp.enabledKey)
    }

    private func disableRelayCatchUp() {
        UserDefaults.standard.removeObject(forKey: RelayCatchUp.enabledKey)
    }

    @Test func staleRelayResultCannotPaintAfterLinkReplacement() async throws {
        enableRelayCatchUp()
        defer { disableRelayCatchUp() }
        let live = try coordinator()
        defer { live.stop() }
        guard let session = live.sessions["m1"] else {
            Issue.record("coordinator did not create the restored m1 session")
            return
        }
        let oldLink = MockMacLink { _, _ in [] }
        let newLink = MockMacLink { _, _ in [] }
        live.linkChanged(session, oldLink)
        live.feedStore.syncState = .connecting

        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let task = Task { @MainActor in
            await live.relayColdOpen(session, on: oldLink, calls: [Self.call]) { _ in
                started.continuation.yield(())
                var iterator = release.stream.makeAsyncIterator()
                _ = await iterator.next()
                return Self.opened
            }
        }
        var startedIterator = started.stream.makeAsyncIterator()
        _ = await startedIterator.next()

        live.linkChanged(session, newLink)
        release.continuation.yield(())
        await task.value

        #expect(live.relayColdOpened["m1"] == nil)
        #expect(live.feedStore.cachedAsOf == nil)
        #expect(live.feedStore.syncState == .connecting)
        #expect(!session.acpmux.isReady)
    }

    @Test func staleRelayResultCannotPaintAfterSessionRemoval() async throws {
        enableRelayCatchUp()
        defer { disableRelayCatchUp() }
        let live = try coordinator()
        defer { live.stop() }
        guard let session = live.sessions["m1"] else {
            Issue.record("coordinator did not create the restored m1 session")
            return
        }
        let link = MockMacLink { _, _ in [] }
        live.linkChanged(session, link)
        live.feedStore.syncState = .connecting

        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let task = Task { @MainActor in
            await live.relayColdOpen(session, on: link, calls: [Self.call]) { _ in
                started.continuation.yield(())
                var iterator = release.stream.makeAsyncIterator()
                _ = await iterator.next()
                return Self.opened
            }
        }
        var startedIterator = started.stream.makeAsyncIterator()
        _ = await startedIterator.next()

        live.forgetMac("m1")
        release.continuation.yield(())
        await task.value

        #expect(live.sessions["m1"] == nil)
        #expect(live.relayColdOpened["m1"] == nil)
        #expect(live.feedStore.cachedAsOf == nil)
        #expect(live.feedStore.syncState == .connecting)
        #expect(!session.acpmux.isReady)
    }
}
#endif
