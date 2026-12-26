import Foundation

/// Chief's messages this phone showed as notifications, kept until the app has the Mac's own
/// copies. The notification service extension writes one per message (it runs for every alert,
/// also when the app was swiped away, which iOS never wakes); the app shows them under the kept
/// transcript when it opens before a link is up (`ChiefSession.showNotified`).
///
/// In the push keychain group, as the push keys and `PushHandover` are, under a service of its
/// own: every build's app and extension have that group, and no device build is signed with the
/// App Group. One item per message, so two extension runs never overwrite each other's.
public struct ShownChiefMessages: Sendable {
    public struct Message: Codable, Equatable, Sendable {
        /// The account it was sent to: another account never sees it.
        public var user: String
        public var mac: String
        public var eventID: String
        public var postedAt: Date
        public var text: String

        public init(user: String, mac: String, eventID: String, postedAt: Date, text: String) {
            self.user = user
            self.mac = mac
            self.eventID = eventID
            self.postedAt = postedAt
            self.text = text
        }
    }

    /// The newest messages kept; older ones come with the Mac's history.
    public static let limit = 50

    public let store: any PushSecretStore

    public init(store: any PushSecretStore) {
        self.store = store
    }

    /// This build's push keychain group; nil when Info.plist names none.
    public static func live(bundle: Bundle = .main) -> ShownChiefMessages? {
        PushKeychainStore.current(bundle: bundle).map {
            ShownChiefMessages(store: PushKeychainStore(group: $0.group, service: "dev.cmux.mobile.push.chief-shown"))
        }
    }

    /// Keeps the message of a delivered notification: `userInfo` as the service extension leaves it
    /// (opened, or withheld and made inert, which carry no text). Nothing for another kind, or with
    /// Show Previews off (the person asked that notifications carry no text).
    public func record(userInfo: [AnyHashable: Any], user: String?, now: Date = Date()) {
        guard let user, let payload = PushPayload(userInfo: userInfo), payload.kind == .chief, payload.previews,
              let mac = payload.mac, !mac.isEmpty, let eventID = payload.eventId, !eventID.isEmpty,
              let text = payload.body?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        let postedAt = payload.postedAt.map { Date(timeIntervalSince1970: Double($0)) } ?? now
        let message = Message(user: user, mac: mac.lowercased(), eventID: eventID, postedAt: postedAt, text: text)
        guard let data = try? JSONEncoder().encode(message) else { return }
        try? store.write(data, account: Self.account(eventID))
        let kept = all()
        for old in kept.sorted(by: { $0.postedAt > $1.postedAt }).dropFirst(Self.limit) { store.delete(Self.account(old.eventID)) }
    }

    /// What is kept for `user`, oldest first.
    public func messages(user: String) -> [Message] {
        all().filter { $0.user == user }.sorted { $0.postedAt < $1.postedAt }
    }

    /// The app has every message of Mac `mac` up to `date`.
    public func forget(mac: String, through date: Date) {
        for message in all() where message.mac == mac.lowercased() && message.postedAt <= date {
            store.delete(Self.account(message.eventID))
        }
    }

    /// Sign-out: no message text stays.
    public func removeAll() { store.deleteAll() }

    private func all() -> [Message] {
        store.readAll().compactMap { try? JSONDecoder().decode(Message.self, from: $0) }
    }

    private static func account(_ eventID: String) -> String {
        "shown." + String(Data(eventID.utf8).base64EncodedString().prefix(200))
    }
}
