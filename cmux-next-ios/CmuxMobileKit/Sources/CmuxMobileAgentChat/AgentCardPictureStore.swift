import Foundation

/// Which chat a card picture is of. Tab ids repeat across Macs and accounts, so a tab id is not
/// enough on its own (as for a terminal's last frame, `TerminalFrameKey`).
public struct AgentCardPictureID: Hashable, Sendable {
    public let accountID: String
    public let macID: String
    public let tabID: String

    /// Nil without an account or a tab: nothing is kept for a chat no account owns.
    public init?(accountID: String, macID: String, tabID: String) {
        guard !accountID.isEmpty, !tabID.isEmpty else { return nil }
        self.accountID = accountID
        self.macID = macID
        self.tabID = tabID
    }

    /// Each part encoded on its own and joined by a character the encoding never uses, so two
    /// chats cannot share a file name.
    var fileComponent: String {
        [accountID, macID, tabID].map(AgentCardPictureStore.encode).joined(separator: ".")
    }
}

/// Each chat tab's grid card as it was last drawn, kept on disk (Caches) so the grid shows it
/// before the chat is read again: on the first grid of a launch, and for a chat whose picture
/// was pushed out of memory (`AgentCardRasterizer` keeps 20). Modelled on a terminal's last
/// frame (`TerminalFrameStore`).
///
/// - One compressed image per chat (account, Mac and tab). Its file name also carries the
///   picture's looks (appearance, page size, text size, resolution: the caller's text), so a
///   picture is only ever handed back for the looks it was drawn in. A picture of other looks is
///   deleted when it is asked for or replaced.
/// - Bounds: at most `countLimit` pictures and `byteLimit` bytes; the ones used longest ago go.
/// - A write names the ticket taken when its picture was drawn and is dropped when a newer
///   picture was written meanwhile or the chat's file was removed after the ticket (its tab
///   closed, the account signed out).
/// - `save` and `load` touch the disk in the caller's thread, in order: call them off the main
///   thread. `ticket`, `looks`, `remove` and `removeAll` never wait for the disk.
public final class AgentCardPictureStore: @unchecked Sendable {
    public let directory: URL
    public let countLimit: Int
    public let byteLimit: Int
    private let io = DispatchQueue(label: "dev.cmux.mobile.agent-card-pictures", qos: .utility)
    private let state = NSLock()
    private var written: [AgentCardPictureID: Int] = [:]
    private var removed: [AgentCardPictureID: Int] = [:]
    /// Tickets issued up to here are void (`removeAll`).
    private var floor = 0
    private var lastTicket = 0
    /// Each chat's file name, by the chat's file component; nil until the folder was listed.
    private var files: [String: String]?

    /// 80 pictures of a phone page at a grid card's resolution are about 8 MB as JPEG; the byte
    /// bound holds for larger pages (a wider screen's).
    public init(directory: URL, countLimit: Int = 80, byteLimit: Int = 24 << 20) {
        self.directory = directory
        self.countLimit = max(1, countLimit)
        self.byteLimit = max(1, byteLimit)
    }

    /// `Caches/cmux-mobile-agent-cards`.
    public static let standard: AgentCardPictureStore = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return AgentCardPictureStore(directory: caches.appendingPathComponent("cmux-mobile-agent-cards", isDirectory: true))
    }()

    static func encode(_ value: String) -> String {
        Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ value: String) -> String? {
        var text = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        return Data(base64Encoded: text).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static let version = "v1"
    private static let fileExtension = "jpg"

    static func fileName(_ id: AgentCardPictureID, looks: String) -> String {
        "\(version).\(id.fileComponent).\(encode(looks)).\(fileExtension)"
    }

    /// A file's chat (its file component) and looks; nil for a file that is not a picture of this format.
    static func parse(_ name: String) -> (chat: String, looks: String)? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 6, parts[0] == version, parts[5] == fileExtension, let looks = decode(parts[4]) else { return nil }
        return (parts[1 ... 3].joined(separator: "."), looks)
    }

    /// A ticket for a picture drawn now, to pass to `save` once it is encoded.
    public func ticket() -> Int {
        state.withLock {
            lastTicket += 1
            return lastTicket
        }
    }

    /// The looks of the picture kept for `id`; nil when none is kept, or the folder was not
    /// listed yet (`prepare`, or any read or write).
    public func looks(of id: AgentCardPictureID) -> String? {
        state.withLock { files?[id.fileComponent] }.flatMap { Self.parse($0)?.looks }
    }

    /// Lists the folder (once), so `looks(of:)` answers.
    public func prepare() {
        io.sync { listIfNeeded() }
    }

    /// Writes the picture drawn under `ticket` in `looks`, unless a newer one was written or the
    /// chat's file was removed since. It replaces the chat's picture, whatever its looks were.
    /// True when written.
    @discardableResult
    public func save(_ data: Data, for id: AgentCardPictureID, looks: String, ticket: Int) -> Bool {
        io.sync {
            listIfNeeded()
            let name = Self.fileName(id, looks: looks)
            let current = state.withLock { () -> Bool in
                guard ticket > floor, ticket > (written[id] ?? 0), ticket > (removed[id] ?? 0) else { return false }
                written[id] = ticket
                return true
            }
            guard current else { return false }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do { try data.write(to: directory.appendingPathComponent(name), options: .atomic) } catch { return false }
            // Removed while it was written: the file goes again.
            let old = state.withLock { () -> String?? in
                guard ticket > floor, ticket > (removed[id] ?? 0) else { return nil }
                let old = files?[id.fileComponent]
                files?[id.fileComponent] = name
                return .some(old)
            }
            guard let old else {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
                return false
            }
            if let old, old != name { try? FileManager.default.removeItem(at: directory.appendingPathComponent(old)) }
            trim(keeping: name)
            return true
        }
    }

    /// The chat's picture when it was drawn in `looks`. One drawn in other looks is never handed
    /// back (a light picture in dark, one laid out for another size) and is deleted. A hit counts
    /// as a use (the pictures used longest ago go first).
    public func load(_ id: AgentCardPictureID, looks: String) -> Data? {
        io.sync {
            listIfNeeded()
            guard let name = state.withLock({ files?[id.fileComponent] }) else { return nil }
            let url = directory.appendingPathComponent(name)
            guard Self.parse(name)?.looks == looks, let data = try? Data(contentsOf: url), !data.isEmpty else {
                state.withLock { if files?[id.fileComponent] == name { files?[id.fileComponent] = nil } }
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return data
        }
    }

    /// Removes the chat's picture (its tab closed); pictures drawn before this are never written.
    public func remove(_ id: AgentCardPictureID) {
        let name = state.withLock { () -> String? in
            removed[id] = lastTicket
            return files?.removeValue(forKey: id.fileComponent)
        }
        let prefix = "\(Self.version).\(id.fileComponent)."
        io.async { [directory] in
            if let name { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
            // Also a file the folder holds that was never listed here.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names where name.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
    }

    /// Removes every picture (sign-out); pictures drawn before this are never written.
    public func removeAll() {
        state.withLock {
            floor = lastTicket
            files = [:]
        }
        io.async { [directory] in try? FileManager.default.removeItem(at: directory) }
    }

    /// Waits for the removals asked for so far (tests).
    public func settle() {
        io.sync {}
    }

    /// The pictures kept: how many, and their bytes (tests and the rig's log). Reads the folder.
    public func usage() -> (count: Int, bytes: Int) {
        io.sync {
            let entries = listing()
            return (entries.count, entries.reduce(0) { $0 + $1.bytes })
        }
    }

    private struct Entry {
        var name: String
        var chat: String
        var bytes: Int
        var used: Date
    }

    private func listing() -> [Entry] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        return urls.compactMap { url in
            guard let parsed = Self.parse(url.lastPathComponent) else { return nil }
            let values = try? url.resourceValues(forKeys: keys)
            return Entry(name: url.lastPathComponent, chat: parsed.chat, bytes: values?.fileSize ?? 0,
                         used: values?.contentModificationDate ?? .distantPast)
        }
    }

    /// The folder's pictures by chat, read once. A chat with two files (a write that was cut
    /// short) keeps the newer.
    private func listIfNeeded() {
        guard state.withLock({ files == nil }) else { return }
        var found: [String: String] = [:]
        for entry in listing().sorted(by: { $0.used < $1.used }) {
            if let older = found[entry.chat] { try? FileManager.default.removeItem(at: directory.appendingPathComponent(older)) }
            found[entry.chat] = entry.name
        }
        state.withLock { if files == nil { files = found } }
    }

    /// Deletes the pictures used longest ago until the folder is within both bounds, and any
    /// file that is not a picture of this format. The picture just written stays.
    private func trim(keeping kept: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where Self.parse(name) == nil && !name.hasPrefix(".") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        var entries = listing().sorted { $0.used < $1.used }
        var bytes = entries.reduce(0) { $0 + $1.bytes }
        var index = 0
        while index < entries.count, entries.count > countLimit || bytes > byteLimit {
            let entry = entries[index]
            guard entry.name != kept else {
                index += 1
                continue
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(entry.name))
            state.withLock { if files?[entry.chat] == entry.name { files?[entry.chat] = nil } }
            bytes -= entry.bytes
            entries.remove(at: index)
        }
    }
}
