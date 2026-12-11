// The outbox's rules are Rust's (linked on iOS only): these run in the kit's iOS simulator tests.
#if canImport(CmuxMobileLinkFFI)
import CmuxConversationCore
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// Aziz, 2026-12-11: "we should keep them so that the user doesn't lose them, including the media
/// it comes with. For each chief. Up to a certain reasonable capacity." A message that has not
/// reached the Mac when the app is closed is on disk with its photos, shows again at the next
/// launch and goes out once when the link is back. Before: it lived in memory and was gone.
///
/// "The app closed" here is a second session and a second store object over the same folder,
/// which is all a relaunch keeps.
@Suite(.serialized) @MainActor struct ChiefDurableOutboxTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "chief-unsent-\(UUID().uuidString)")
    private let photo = Data((0..<4096).map { UInt8($0 % 251) })

    /// The stores made so far: a "relaunch" reads the folder after the last run's writes landed
    /// (one process has one store; its writes are off the main thread).
    private final class Made { var stores: [UnsentStore] = [] }
    private let made = Made()

    private func disk(account: String? = "acct_1", messages: Int = UnsentStore.messageLimit, bytes: Int = UnsentStore.byteLimit) -> UnsentStore {
        made.stores.forEach { $0.flush() }
        let store = UnsentStore(directory: folder, messageLimit: messages, byteLimit: bytes)
        store.activate(account: account)
        made.stores.append(store)
        return store
    }

    private func session(_ mac: FakeMacChief?, macID: String = "mac-studio", on disk: UnsentStore) -> ChiefSession {
        let session = ChiefSession(backend: ChiefOfflineBackend(), unsent: disk)
        session.macID = macID
        session.macName = "Studio"
        if let mac { session.use(mac.link()) } else { session.use(ChiefOfflineBackend()) }
        return session
    }

    private func row(_ session: ChiefSession, _ text: String) -> ConversationMessage? {
        session.store.messages.last { $0.text == text }
    }

    private func settle() async throws {
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(200))
    }

    /// Sends `text` (with a photo) into a link that drops, and waits until it is waiting.
    private func sendIntoADroppedLink(_ session: ChiefSession, _ mac: FakeMacChief, _ text: String, photo: Data? = nil) async throws {
        try await waitUntil("Chief to connect") { session.store.meID != nil }
        mac.next = .dropLink(landed: false)
        let images = photo.map { [ConversationComposeImage(data: $0, width: 640, height: 480, mimeType: "image/jpeg")] } ?? []
        #expect(session.send(ConversationComposeMessage(text: text, images: images), asksForAlerts: false))
        let before = mac.attempts
        try await waitUntil("the dead link's send to end") { mac.attempts >= before && mac.pendingDrops == 0 && row(session, text)?.delivery?.isWaiting == true }
        session.use(ChiefOfflineBackend())
        session.store.stop()
    }

    @Test(.timeLimit(.minutes(1))) func aMessageAndItsPhotoOutliveTheAppAndGoOutOnce() async throws {
        let mac = FakeMacChief()
        let first = session(mac, on: disk())
        try await sendIntoADroppedLink(first, mac, "the screenshot", photo: photo)
        #expect(mac.stored.isEmpty)

        // The app is closed and opened: a new session, a new store object, the same folder.
        let kept = disk()
        kept.flush()
        #expect(kept.usage.messages == 1 && kept.usage.bytes == photo.count)
        let second = session(nil, on: kept)
        defer { second.store.stop() }
        let shown = try #require(row(second, "the screenshot"), "it shows before any link")
        #expect(shown.delivery?.isWaiting == true)
        #expect(shown.attachments.first?.localData == photo, "with its photo")
        #expect(shown.attachments.first?.width == 640 && shown.attachments.first?.height == 480)

        second.use(mac.link())
        try await waitUntil("the message to reach the Mac") { mac.stored.count == 1 && row(second, "the screenshot")?.seq != nil }
        try await settle()
        #expect(mac.stored.map(\.text) == ["the screenshot"], "once")
        #expect(mac.media[mac.stored[0].clientMessageID ?? ""] == [photo], "the Mac has the photo's bytes")
        #expect(second.store.messages.filter { $0.text == "the screenshot" }.count == 1, "one bubble")
        kept.flush()
        #expect(kept.usage.messages == 0, "delivered: it leaves the disk")
        #expect((try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty ?? true)
    }

    /// The Mac took it but the app closed before its answer: the resend is answered with the Mac's copy.
    @Test(.timeLimit(.minutes(1))) func aMessageTheMacAlreadyHasIsNotPostedTwiceAfterARelaunch() async throws {
        let mac = FakeMacChief()
        let first = session(mac, on: disk())
        try await waitUntil("Chief to connect") { first.store.meID != nil }
        mac.next = .dropLink(landed: true)
        #expect(first.send(ConversationComposeMessage(text: "ship it"), asksForAlerts: false))
        try await waitUntil("the dead link's send to end") { mac.pendingDrops == 0 && row(first, "ship it")?.delivery?.isWaiting == true }
        first.store.stop()

        let second = session(mac, on: disk())
        defer { second.store.stop() }
        try await waitUntil("the message to show as the Mac's") { row(second, "ship it")?.seq != nil }
        try await settle()
        #expect(mac.stored.map(\.text) == ["ship it"])
        #expect(second.store.messages.filter { $0.text == "ship it" }.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aRefusedMessageComesBackNotDeliveredAndIsNotSentByItself() async throws {
        let mac = FakeMacChief()
        let first = session(mac, on: disk())
        try await waitUntil("Chief to connect") { first.store.meID != nil }
        mac.next = .refuse
        #expect(first.send(ConversationComposeMessage(text: "rm -rf"), asksForAlerts: false))
        try await waitUntil("Not Delivered") { row(first, "rm -rf")?.delivery?.isFailed == true }
        first.store.stop()

        let second = session(mac, on: disk())
        defer { second.store.stop() }
        try await waitUntil("the new link to connect") { second.store.connection == .connected }
        try await settle()
        #expect(row(second, "rm -rf")?.delivery?.isFailed == true)
        #expect(mac.attempts == 1, "a refusal is never sent again by itself")
        // Try Again sends it.
        second.store.retry(rowID: try #require(row(second, "rm -rf")).rowID)
        try await waitUntil("Try Again to reach the Mac") { mac.stored.count == 1 }
    }

    /// Each Chief keeps its own: a message for one Mac's Chief never shows or goes to another's.
    @Test(.timeLimit(.minutes(1))) func aMessageIsKeptForItsOwnChief() async throws {
        let studio = FakeMacChief(), laptop = FakeMacChief()
        let first = session(studio, on: disk())
        try await sendIntoADroppedLink(first, studio, "for the studio")

        let onLaptop = session(laptop, macID: "mac-laptop", on: disk())
        defer { onLaptop.store.stop() }
        try await waitUntil("the laptop's Chief to connect") { onLaptop.store.connection == .connected }
        try await settle()
        #expect(row(onLaptop, "for the studio") == nil)
        #expect(laptop.stored.isEmpty)
        #expect(onLaptop.takeUnsentText() == nil, "nor in the other Chief's composer")

        // Back on the studio, in the same run: it shows again and goes out.
        onLaptop.macID = "mac-studio"
        onLaptop.use(studio.link())
        try await waitUntil("the message to reach the studio") { studio.stored.map(\.text) == ["for the studio"] }
    }

    /// Past the room for media the oldest message's photo goes and its text stays, saying so.
    @Test(.timeLimit(.minutes(1))) func pastTheRoomTheOldestPhotoGoesAndItsTextStays() async throws {
        let mac = FakeMacChief()
        let small = disk(bytes: photo.count + 100)
        let first = session(mac, on: small)
        try await waitUntil("Chief to connect") { first.store.meID != nil }
        // The Mac stays away: each send, and each resend on a new link, is lost with its link.
        mac.away = true
        let image = ConversationComposeImage(data: photo, width: 640, height: 480, mimeType: "image/jpeg")
        #expect(first.send(ConversationComposeMessage(text: "older", images: [image]), asksForAlerts: false))
        try await waitUntil("older to wait") { mac.attempts == 1 && mac.pendingDrops == 0 && row(first, "older")?.delivery?.isWaiting == true }
        first.use(ChiefOfflineBackend())
        first.use(mac.link())
        try await waitUntil("older's resend to be lost too") { mac.attempts == 2 && mac.pendingDrops == 0 && row(first, "older")?.delivery?.isWaiting == true }
        first.use(ChiefOfflineBackend())
        first.use(mac.link())
        try await waitUntil("the link to be up") { first.store.meID != nil && mac.attempts == 3 && mac.pendingDrops == 0 }
        #expect(first.send(ConversationComposeMessage(text: "newer", images: [image]), asksForAlerts: false))
        try await waitUntil("newer to wait") { mac.pendingDrops == 0 && row(first, "newer")?.delivery?.isWaiting == true }
        first.use(ChiefOfflineBackend())
        mac.away = false
        first.store.stop()
        small.flush()
        #expect(small.usage.bytes == photo.count)

        let second = session(nil, on: disk(bytes: photo.count + 100))
        defer { second.store.stop() }
        let older = try #require(row(second, "older"))
        #expect(older.delivery?.lostAttachment == true, "its row says to add the attachment again")
        #expect(older.attachments.isEmpty)
        #expect(row(second, "newer")?.attachments.first?.localData == photo)
        second.use(mac.link())
        try await waitUntil("the newer one to reach the Mac") { mac.stored.map(\.text).contains("newer") }
        try await settle()
        #expect(!mac.stored.map(\.text).contains("older"), "never sent without the photo by itself")
    }

    @Test(.timeLimit(.minutes(1))) func signOutEmptiesItAndAnotherAccountSeesNothing() async throws {
        let mac = FakeMacChief()
        let first = session(mac, on: disk())
        try await sendIntoADroppedLink(first, mac, "mine", photo: photo)

        let other = session(nil, on: disk(account: "acct_2"))
        #expect(row(other, "mine") == nil, "another account never sees it")
        other.store.stop()

        let again = disk()
        let signedIn = session(nil, on: again)
        #expect(row(signedIn, "mine") != nil)
        signedIn.discardTranscripts()
        again.flush()
        #expect(!FileManager.default.fileExists(atPath: folder.path), "sign-out removes every account's")
        signedIn.store.stop()
        #expect(row(session(nil, on: disk()), "mine") == nil)
    }
}
#endif
