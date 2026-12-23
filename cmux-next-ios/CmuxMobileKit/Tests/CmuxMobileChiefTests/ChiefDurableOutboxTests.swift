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
    private func sendIntoADroppedLink(_ session: ChiefSession, _ mac: FakeMacChief, _ text: String, photo: Data? = nil,
                                      type: String = "image/jpeg") async throws {
        try await waitUntil("Chief to connect") { session.store.meID != nil }
        mac.next = .dropLink(landed: false)
        let images = photo.map { [ConversationComposeImage(data: $0, width: 640, height: 480, mimeType: type)] } ?? []
        #expect(session.send(ConversationComposeMessage(text: text, images: images), asksForAlerts: false))
        let before = mac.attempts
        try await waitUntil("the dead link's send to end") { mac.attempts >= before && mac.pendingDrops == 0 && row(session, text)?.delivery?.isWaiting == true }
        session.use(ChiefOfflineBackend())
        session.store.stop()
    }

    @Test(.timeLimit(.minutes(3))) func aMessageAndItsPhotoOutliveTheAppAndGoOutOnce() async throws {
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
    @Test(.timeLimit(.minutes(3))) func aMessageTheMacAlreadyHasIsNotPostedTwiceAfterARelaunch() async throws {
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

    @Test(.timeLimit(.minutes(3))) func aRefusedMessageComesBackNotDeliveredAndIsNotSentByItself() async throws {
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
    @Test(.timeLimit(.minutes(3))) func aMessageIsKeptForItsOwnChief() async throws {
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

    /// Aziz: never lose a message silently. Past this Chief's room the new message is refused when
    /// it is sent and stays with its sender (the composer); what waits is never let go for it, so
    /// a closed app finds every message the screen showed, and they go out in the order sent.
    /// Before (real pair, 2026-12-12): 54 queued offline all showed as waiting, the file kept 50
    /// by dropping the oldest, and the first four were gone after a relaunch.
    @Test(.timeLimit(.minutes(3))) func pastTheRoomTheNewMessageIsRefusedAndEveryKeptOneGoesOutInOrder() async throws {
        let mac = FakeMacChief()
        let small = disk(messages: 3)
        let first = session(mac, on: small)
        try await waitUntil("Chief to connect") { first.store.meID != nil }
        // The Mac stays away: each send is lost with its link and waits.
        mac.away = true
        for text in ["one", "two", "three"] {
            #expect(first.send(ConversationComposeMessage(text: text), asksForAlerts: false))
            try await waitUntil("\(text) to wait") { mac.pendingDrops == 0 && row(first, text)?.delivery?.isWaiting == true }
        }
        let fourth = ConversationComposeMessage(text: "four")
        #expect(first.sendRefusal(for: fourth) == .tooManyWaiting, "the sender is told why")
        #expect(!first.send(fourth, asksForAlerts: false), "the fourth is refused")
        #expect(row(first, "four") == nil, "it never shows as waiting")
        first.sendKeepingDraft(fourth, asksForAlerts: false)
        #expect(first.takeUnsentText() == "four", "it stays with its sender")
        try await settle()
        try await waitUntil("the lost sends to end") { mac.pendingDrops == 0 }
        small.flush()
        #expect(small.entries(for: "mac:mac-studio").count == 3, "the file holds what the screen shows")

        // The app is closed and opened, still without the Mac.
        first.use(ChiefOfflineBackend())
        first.store.stop()
        mac.away = false
        let kept = disk(messages: 3)
        let second = session(nil, on: kept)
        defer { second.store.stop() }
        let waiting = second.store.messages.filter { $0.delivery?.isWaiting == true }.map(\.text)
        #expect(waiting == ["one", "two", "three"], "every one of them, none let go for a newer one")
        #expect(second.sendRefusal(for: fourth) == .tooManyWaiting, "the room is still used after a relaunch")

        second.use(mac.link())
        try await waitUntil("all three to reach the Mac") { mac.stored.count == 3 }
        try await settle()
        #expect(mac.stored.map(\.text) == ["one", "two", "three"], "once each, in the order sent")
        kept.flush()
        #expect(kept.usage.messages == 0)
        #expect(second.sendRefusal(for: fourth) == nil, "delivered: there is room again")
    }

    /// A message the Mac refused keeps its place: new ones are refused, not it let go.
    @Test(.timeLimit(.minutes(3))) func aNotDeliveredMessageIsNotLetGoForANewOne() async throws {
        let mac = FakeMacChief()
        let small = disk(messages: 1)
        let first = session(mac, on: small)
        try await waitUntil("Chief to connect") { first.store.meID != nil }
        mac.next = .refuse
        #expect(first.send(ConversationComposeMessage(text: "refused"), asksForAlerts: false))
        try await waitUntil("Not Delivered") { row(first, "refused")?.delivery?.isFailed == true }
        #expect(!first.send(ConversationComposeMessage(text: "newer"), asksForAlerts: false))
        try await settle()
        small.flush()
        #expect(small.entries(for: "mac:mac-studio").map { $0.failure != nil } == [true], "the refused one is still kept")
        #expect(mac.stored.isEmpty)
        first.store.stop()
    }

    /// The room for media is the same rule: a photo there is no room for is refused with its
    /// message, and no kept photo is let go for it.
    @Test(.timeLimit(.minutes(3))) func pastTheMediaRoomTheNewPhotoIsRefusedAndTheKeptOneStays() async throws {
        let mac = FakeMacChief()
        let small = disk(bytes: photo.count + 100)
        let first = session(mac, on: small)
        try await sendIntoADroppedLink(first, mac, "older", photo: photo)
        let image = ConversationComposeImage(data: photo, width: 640, height: 480, mimeType: "image/jpeg")

        let kept = disk(bytes: photo.count + 100)
        let second = session(nil, on: kept)
        defer { second.store.stop() }
        let newer = ConversationComposeMessage(text: "newer", images: [image])
        #expect(second.sendRefusal(for: newer) == .mediaRoomUsed)
        #expect(second.sendRefusal(for: ConversationComposeMessage(text: "text only")) == nil, "text takes no media room")
        let huge = ConversationComposeImage(data: photo + photo, width: 640, height: 480, mimeType: "image/jpeg")
        #expect(second.sendRefusal(for: ConversationComposeMessage(text: "", images: [huge])) == .attachmentsTooLarge)
        let older = try #require(row(second, "older"))
        #expect(older.delivery?.isWaiting == true && older.attachments.first?.localData == photo, "the kept photo is whole")
        second.use(mac.link())
        try await waitUntil("older to reach the Mac") { mac.stored.map(\.text) == ["older"] }
        #expect(mac.media[mac.stored[0].clientMessageID ?? ""] == [photo])
    }

    /// After a relaunch without the Mac, what is kept shows at once as waiting, from disk. The app
    /// makes its Chief on no backend, then learns the account and the Mac, in either order, and
    /// may use no backend until the link is back. Before (real pair, 2026-12-12): the kept
    /// messages were not on screen until the link returned.
    @Test(.timeLimit(.minutes(3)), arguments: [true, false])
    func keptMessagesShowAtOnceAfterARelaunchWithoutTheMac(accountFirst: Bool) async throws {
        let mac = FakeMacChief()
        let first = session(mac, on: disk())
        try await sendIntoADroppedLink(first, mac, "still here", photo: photo)

        made.stores.forEach { $0.flush() }
        let kept = UnsentStore(directory: folder)
        made.stores.append(kept)
        let second = ChiefSession(backend: ChiefOfflineBackend(), unsent: kept)
        defer { second.store.stop() }
        if accountFirst {
            second.useTranscriptAccount("acct_1")
            second.macID = "mac-studio"
        } else {
            second.macID = "mac-studio"
            second.useTranscriptAccount("acct_1")
        }
        let shown = try #require(row(second, "still here"), "on screen before any link or backend")
        #expect(shown.delivery?.isWaiting == true)
        #expect(shown.attachments.first?.localData == photo)

        second.use(mac.link())
        try await waitUntil("it to reach the Mac") { mac.stored.count == 1 }
        try await settle()
        #expect(mac.stored.map(\.text) == ["still here"], "once")
        #expect(second.store.messages.filter { $0.text == "still here" }.count == 1, "one bubble")
    }

    /// A photo goes out again as the type it was first sent as: the Mac keeps one record of a
    /// photo's bytes and refuses a message that names them as another type (`attachment_mismatch`).
    /// Before: every photo sent again was named a JPEG, whatever it was.
    @Test(.timeLimit(.minutes(3))) func aPhotoGoesOutAgainAsTheTypeItWasSentAs() async throws {
        let mac = FakeMacChief()
        let first = session(mac, on: disk())
        try await sendIntoADroppedLink(first, mac, "a png", photo: photo, type: "image/png")
        #expect(mac.uploadTypes == ["image/png"])

        let second = session(mac, on: disk())
        defer { second.store.stop() }
        try await waitUntil("the message to reach the Mac") { mac.stored.count == 1 }
        #expect(mac.uploadTypes == ["image/png", "image/png"], "the same claim after a relaunch")
    }

    @Test(.timeLimit(.minutes(3))) func signOutEmptiesItAndAnotherAccountSeesNothing() async throws {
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
