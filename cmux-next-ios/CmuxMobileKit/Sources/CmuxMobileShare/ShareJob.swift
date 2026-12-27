import Foundation

/// One share: what the person picked in another app's Share sheet, the text they typed and where
/// it goes. The extension writes it into the App Group (``ShareInbox``) and opens cmux, which sends
/// it over its link to the Mac and shows its progress.
public struct ShareJob: Codable, Sendable, Equatable, Identifiable {
    public struct Item: Codable, Sendable, Equatable, Identifiable {
        public enum Kind: String, Codable, Sendable {
            case image, video, file
        }

        public var id: String
        public var kind: Kind
        /// The name it is sent as ("IMG_0042.HEIC", "Report.pdf").
        public var name: String
        /// Its file in the job's folder: a plain file name.
        public var file: String
        /// The uniform type identifier it was shared as.
        public var uti: String
        public var byteCount: Int64

        public init(id: String = UUID().uuidString, kind: Kind, name: String, file: String, uti: String, byteCount: Int64) {
            self.id = id
            self.kind = kind
            self.name = name
            self.file = file
            self.uti = uti
            self.byteCount = byteCount
        }
    }

    public var id: UUID
    /// The account the person shared as (the snapshot's): another account's job is never sent.
    public var userID: String?
    public var destination: ShareDestination
    public var text: String
    public var items: [Item]
    public var createdAt: Date

    public init(id: UUID = UUID(), userID: String?, destination: ShareDestination, text: String, items: [Item],
                createdAt: Date = Date()) {
        self.id = id
        self.userID = userID
        self.destination = destination
        self.text = text
        self.items = items
        self.createdAt = createdAt
    }

    public var byteCount: Int64 { items.reduce(0) { $0 + $1.byteCount } }

    /// Whether there is anything to send.
    public var isEmpty: Bool { items.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// Limits the extension checks before it hands a share over.
public enum ShareLimits {
    /// Items in one share (the Share sheet's activation rule asks for no more).
    public static let maxItems = 20
    /// The largest video Chief takes after its 720p copy (ConversationVideoPolicy, the owner's 100 MB).
    public static let chiefVideoBytes: Int64 = 100 << 20
    /// A share waits this long for its Mac before it is dropped from the inbox.
    public static let maxAge: TimeInterval = 7 * 24 * 3600
    /// A folder the extension started and never finished (it was killed) goes after this.
    public static let abandonedAge: TimeInterval = 3600
}

/// The link the extension opens to hand a share to the app: `<app bundle id>://share?job=<uuid>`.
/// The scheme is the app's own bundle id, so a tagged dev build, NIGHTLY and the App Store app on
/// one phone each get their own shares (`cmux://` is claimed by every build).
public enum ShareURL {
    public static let host = "share"

    public static func make(scheme: String, job: UUID) -> URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.queryItems = [URLQueryItem(name: "job", value: job.uuidString)]
        return parts.url
    }

    /// The job a share link names, when `url` is one for `scheme`.
    public static func job(in url: URL, scheme: String) -> UUID? {
        guard url.scheme?.lowercased() == scheme.lowercased(), url.host?.lowercased() == host,
              let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "job" })?.value
        else { return nil }
        return UUID(uuidString: value)
    }

    /// The app's bundle id from an extension's own (`<app>.share`).
    public static func appBundleID(fromExtension id: String) -> String {
        id.hasSuffix(".share") ? String(id.dropLast(".share".count)) : id
    }
}
