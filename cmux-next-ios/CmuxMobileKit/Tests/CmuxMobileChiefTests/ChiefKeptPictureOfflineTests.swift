import CmuxConversationCore
import CmuxMobileTransport
import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileChief

/// "Never show gaps": a relaunch with no link draws a delivered picture from this phone's disk
/// with its kept row. Before (real pair, 2026-12-13, V8.2), the kept row showed a grey
/// placeholder under "Connecting…" at +10 s and +30 s though the picture's 2.9 MB were in the
/// kept files: the disk was asked only by the Mac's backend, once the link was back.
@Suite @MainActor struct ChiefKeptPictureOfflineTests {
    @Test(.timeLimit(.minutes(2))) func aRelaunchWithNoLinkDrawsTheKeptPicture() async throws {
        let disk = ChiefAttachmentDiskTests.Disk()
        let folder = FileManager.default.temporaryDirectory.appending(path: "chief-kept-picture-\(UUID().uuidString)")
        defer {
            disk.remove()
            try? FileManager.default.removeItem(at: folder)
        }
        let hash = SHA256.hash(data: tinyPNG).map { String(format: "%02x", $0) }.joined()
        let scope = try #require(ChiefAttachmentBytes.scope(accountID: "acct_1", macID: "mac-studio"))

        // The first run, with the Mac: the picture is read once and its message kept.
        let transcripts = ConversationTranscriptCache(directory: folder, writeDelay: .milliseconds(0))
        transcripts.activate(account: "acct_1")
        let mac = ScriptedChiefMac([(true, ScriptedChiefMac.report)])
        _ = mac.daemon.seedChiefPhoto(tinyPNG, hash: hash)
        let link = MockMacLink { _, request in mac.respond(request) }
        let channel = try await link.openChannel(service: ChiefDaemonBackend.service, args: [:])
        let run = disk.launch()
        let first = ChiefSession(backend: ChiefOfflineBackend(), transcripts: transcripts, keptBytes: run)
        first.macID = "mac-studio"
        first.use(ChiefDaemonBackend(client: DaemonClient(channel: channel), conversationID: "conv_chief", keptBytes: run, keptScope: scope))
        try await waitUntil("the picture to be read and drawn") {
            first.store.messages.contains { $0.attachments.first?.localData == tinyPNG }
        }
        try await waitUntil("its message to be kept") {
            transcripts.cached("mac:mac-studio")?.messages.contains { !$0.attachments.isEmpty } == true
        }
        #expect(disk.files.holds(scope: scope, hash: hash))
        first.use(ChiefOfflineBackend())
        first.store.stop()
        transcripts.flush()

        // The app is opened again with no link: nothing in memory, no backend but the offline one.
        let relaunched = ConversationTranscriptCache(directory: folder, writeDelay: .milliseconds(0))
        relaunched.activate(account: "acct_1")
        let second = ChiefSession(backend: ChiefOfflineBackend(), transcripts: relaunched, keptBytes: disk.launch())
        defer { second.store.stop() }
        second.macID = "mac-studio"
        try await waitUntil("the kept rows to show") { second.store.isShowingKeptTranscript }
        let row = try #require(second.store.messages.first { !$0.attachments.isEmpty })
        #expect(row.attachments.first?.localData == tinyPNG, "drawn from disk with its row, with no link")
        #expect(mac.daemon.reads.count == 1, "read from the Mac once, in the first run")

        // Another account on this phone, or another Mac, is shown the row without the picture.
        for (account, macID) in [("acct_2", "mac-studio"), ("acct_1", "mac-other")] {
            let other = ChiefAttachmentBytes.scope(accountID: account, macID: macID)
            #expect(other.flatMap { disk.launch().data(hash, scope: $0) } == nil)
        }
    }
}
