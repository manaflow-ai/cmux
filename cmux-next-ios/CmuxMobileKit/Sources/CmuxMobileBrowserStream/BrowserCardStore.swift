import CoreGraphics
import Foundation
import ImageIO

/// Which browser tab's card picture, and for which page size.
///
/// `tabID` is the tab's lasting id on its Mac (its `tab_` resource id): the tab's own id is its
/// surface's number, and a Mac that restarted numbers its surfaces again, so a picture kept under
/// it could come back on another tab's card. A page laid out at another width or scale is another
/// picture: a card shows the page as it would open on this screen.
public struct BrowserCardKey: Hashable, Sendable {
    /// Whose picture it is: the Mac's page streamed here, or this iPhone's own web view.
    public enum Kind: String, Sendable { case stream, phone }

    public var accountID: String
    public var macID: String
    public var tabID: String
    public var kind: Kind
    /// The page's width in CSS pixels (points).
    public var width: Int
    /// The picture's pixels per point, in hundredths.
    public var scale: Int

    public init(accountID: String, macID: String, tabID: String, kind: Kind, width: Int, scale: Double) {
        self.accountID = accountID
        self.macID = macID
        self.tabID = tabID
        self.kind = kind
        self.width = width
        self.scale = Int((scale * 100).rounded())
    }

    /// Every picture of the tab starts with this (its sizes and kinds follow).
    var tabPrefix: String {
        "v1-" + [accountID, macID, tabID].map(Self.encode).joined(separator: "-") + "-"
    }

    /// Each part is encoded by itself, so two identities never meet in one file name.
    var fileName: String { "\(tabPrefix)\(kind.rawValue)-w\(width)s\(scale).card" }

    private static func encode(_ value: String) -> String {
        Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// The last picture of each browser tab's page, kept on disk so a tab's grid card shows its page
/// after a relaunch instead of a globe, before the tab is opened again (a browser card's picture
/// was the stream decoder's last frame, in memory only). One compressed picture per key; a tab's
/// pictures go when it closes, and the oldest go when the folder passes its limits.
///
/// All reads and writes run in order on one background queue: a save never lands after the
/// removal that followed it, and nothing is encoded, decoded or written on the main thread.
public final class BrowserCardStore: @unchecked Sendable {
    /// What a picture shows and when it was taken.
    public struct Info: Codable, Equatable, Sendable {
        /// The address its Mac listed for the tab when the picture was taken (what a new page of
        /// the tab would load).
        public var source: String?
        /// The address of the page in the picture (after redirects, or where the person went).
        public var page: String?
        /// Seconds since 1970.
        public var takenAt: Double
        /// The page's own background (`#rrggbb`), which a card draws around the picture.
        public var background: String?
        /// The picture is the tab's own page as the person left it (not one taken for the card).
        public var own: Bool?

        public init(source: String?, page: String?, takenAt: Double, background: String? = nil, own: Bool? = nil) {
            self.source = source
            self.page = page
            self.takenAt = takenAt
            self.background = background
            self.own = own
        }
    }

    public struct Limits: Equatable, Sendable {
        public var files = 160
        public var bytes = 64 << 20
        public init(files: Int = 160, bytes: Int = 64 << 20) {
            self.files = files
            self.bytes = bytes
        }
    }

    public let directory: URL
    public let limits: Limits
    private let queue = DispatchQueue(label: "dev.cmux.mobile.browser-cards", qos: .utility)

    public init(directory: URL, limits: Limits = Limits()) {
        self.directory = directory
        self.limits = limits
    }

    /// `Caches/cmux-mobile-browser-cards`.
    public static let standard: BrowserCardStore = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return BrowserCardStore(directory: caches.appendingPathComponent("cmux-mobile-browser-cards", isDirectory: true))
    }()

    public func url(for key: BrowserCardKey) -> URL { directory.appendingPathComponent(key.fileName) }

    /// Keeps `image` as the key's picture (replacing the one before).
    public func save(_ image: CGImage, info: Info, for key: BrowserCardKey) {
        queue.async { [self] in
            guard let file = Self.encode(image, info: info) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? file.write(to: url(for: key), options: .atomic)
            prune()
        }
    }

    /// The key's picture, decoded, and what it shows; `done` runs on the store's queue.
    public func load(_ key: BrowserCardKey, done: @escaping @Sendable (CGImage?, Info?) -> Void) {
        queue.async { [self] in
            guard let file = try? Data(contentsOf: url(for: key)), let (info, image) = Self.decode(file) else {
                return done(nil, nil)
            }
            done(image, info)
        }
    }

    /// Removes every picture of the tab (each size, either kind).
    public func remove(accountID: String, macID: String, tabID: String) {
        let prefix = BrowserCardKey(accountID: accountID, macID: macID, tabID: tabID, kind: .stream, width: 0, scale: 1).tabPrefix
        queue.async { [self] in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names where name.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    /// Returns once everything asked so far is done (tests).
    public func flush() { queue.sync {} }

    /// The oldest pictures go until the folder is within its limits.
    private func prune() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return }
        let entries = files.compactMap { file -> (url: URL, date: Date, bytes: Int)? in
            guard let values = try? file.resourceValues(forKeys: keys) else { return nil }
            return (file, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
        }.sorted { ($0.date, $0.url.lastPathComponent) > ($1.date, $1.url.lastPathComponent) }
        var count = 0, bytes = 0
        for entry in entries {
            count += 1
            bytes += entry.bytes
            if count > limits.files || bytes > limits.bytes { try? FileManager.default.removeItem(at: entry.url) }
        }
    }

    // MARK: The file: a length, what the picture shows (JSON), then the picture (JPEG)

    static func encode(_ image: CGImage, info: Info) -> Data? {
        guard let header = try? JSONEncoder().encode(info), header.count < 1 << 16 else { return nil }
        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        var file = Data([UInt8(header.count >> 8), UInt8(header.count & 0xff)])
        file.append(header)
        file.append(jpeg as Data)
        return file
    }

    static func decode(_ file: Data) -> (Info, CGImage)? {
        guard file.count > 2 else { return nil }
        let length = Int(file[file.startIndex]) << 8 | Int(file[file.startIndex + 1])
        guard file.count > 2 + length,
              let info = try? JSONDecoder().decode(Info.self, from: file.subdata(in: file.startIndex + 2..<file.startIndex + 2 + length)),
              let source = CGImageSourceCreateWithData(file.subdata(in: (file.startIndex + 2 + length)..<file.endIndex) as CFData, nil),
              // Decoded here, on the store's queue, not when the card first draws it.
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return (info, image)
    }
}
