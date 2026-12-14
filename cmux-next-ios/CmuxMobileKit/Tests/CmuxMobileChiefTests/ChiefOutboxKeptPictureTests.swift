// The outbox's rules are Rust's (linked on iOS only): this runs in the kit's iOS simulator tests.
#if canImport(CmuxMobileLinkFFI)
import CmuxConversationCore
import CmuxMobileModel
import CmuxMobileTransport
import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileChief

/// The outbox and the kept pictures together. The outbox (``UnsentStore``) holds a picture only
/// until the Mac has its message; the kept pictures (``ChiefAttachmentBytes``) hold the delivered
/// bytes by hash. So a picture that waited in the outbox and went out after a reconnect is in the
/// kept pictures from its upload on, and neither that connection nor the next launch reads it
/// back from the Mac.
@Suite(.serialized) @MainActor struct ChiefOutboxKeptPictureTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "chief-unsent-kept-\(UUID().uuidString)")

    /// A session reads Chief's engine as soon as it has the Mac's backend: ``ScriptedChiefMac``
    /// answers that, and its ``FakeDaemon`` everything else.
    private func backend(_ mac: ScriptedChiefMac, kept: ChiefAttachmentBytes, scope: String) async throws -> ChiefDaemonBackend {
        let link = MockMacLink { _, request in mac.respond(request) }
        let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])
        return ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief", keptBytes: kept, keptScope: scope)
    }

    @Test(.timeLimit(.minutes(2))) func aPictureSentFromTheOutboxAfterAReconnectIsKeptAndNeverReadBack() async throws {
        let disk = ChiefAttachmentDiskTests.Disk()
        defer {
            disk.remove()
            try? FileManager.default.removeItem(at: folder)
        }
        let scope = try #require(ChiefAttachmentBytes.scope(accountID: "acct_1", macID: "mac-studio"))
        let hash = SHA256.hash(data: tinyPNG).map { String(format: "%02x", $0) }.joined()

        // Sent into a link that drops: the message waits in the outbox, on disk with its picture.
        let unsent = UnsentStore(directory: folder)
        unsent.activate(account: "acct_1")
        let dropped = FakeMacChief()
        let first = ChiefSession(backend: ChiefOfflineBackend(), unsent: unsent)
        first.macID = "mac-studio"
        first.macName = "Studio"
        first.use(dropped.link())
        try await waitUntil("Chief to connect") { first.store.meID != nil }
        dropped.next = .dropLink(landed: false)
        let image = ConversationComposeImage(data: tinyPNG, width: 4, height: 3, mimeType: "image/png")
        #expect(first.send(ConversationComposeMessage(text: "the chart", images: [image]), asksForAlerts: false))
        try await waitUntil("the dead link's send to end") {
            dropped.pendingDrops == 0 && first.store.messages.last { $0.text == "the chart" }?.delivery?.isWaiting == true
        }
        first.use(ChiefOfflineBackend())
        first.store.stop()
        unsent.flush()
        #expect(unsent.usage.messages == 1)
        #expect(!disk.files.holds(scope: scope, hash: hash), "not delivered: only the outbox has it")

        // The app is opened again and the link comes back: the outbox sends it over the real backend.
        let kept = UnsentStore(directory: folder)
        kept.activate(account: "acct_1")
        let mac = ScriptedChiefMac([(true, ScriptedChiefMac.report)])
        let daemon = mac.daemon
        let second = ChiefSession(backend: ChiefOfflineBackend(), unsent: kept)
        second.macID = "mac-studio"
        second.macName = "Studio"
        second.use(ChiefOfflineBackend())
        #expect(second.store.messages.last { $0.text == "the chart" }?.attachments.first?.localData == tinyPNG)
        let live = try await backend(mac, kept: disk.launch(), scope: scope)
        second.use(live)
        // The fake Mac's own records are read only once the send is over: it writes them on the
        // link's thread, and the session's row is what says the Mac answered.
        try await waitUntil("the picture's message to reach the Mac") {
            second.store.messages.last { $0.text == "the chart" }?.seq != nil
        }
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(daemon.sentParts.filter { parts in parts.contains { $0["hash"] as? String == hash } }.count == 1, "once")
        kept.flush()
        #expect(kept.usage.messages == 0, "delivered: it leaves the outbox")
        #expect(disk.files.holds(scope: scope, hash: hash), "and its bytes are among the kept pictures")
        #expect(daemon.reads.isEmpty, "the connection that sent it reads nothing back")
        second.use(ChiefOfflineBackend())
        second.store.stop()

        // The next launch draws it from disk, on the page itself.
        let later = try await backend(mac, kept: disk.launch(), scope: scope)
        var events = later.events().makeAsyncIterator()
        _ = await events.next()
        let page = try await later.newestPage(limit: ChiefDaemonBackend.newestPageSize)
        let mine = try #require(page.messages.first { !$0.attachments.isEmpty })
        #expect(mine.attachments.first?.localData == tinyPNG)
        await later.setTyping(true)
        #expect(daemon.reads.isEmpty, "nor does the next launch")
        later.close()
    }
}
#endif
