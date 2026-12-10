import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// One thought written on this iPhone: a task for an agent, or an idea to keep. Plain text; its first
/// line is its title, as in Notes.
public struct PhoneDraft: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var text: String
    public var createdAt: Date
    public var updatedAt: Date
    /// Written while no Mac was online: it waits to be sent, and Workspaces offers it once a Mac is
    /// back ("1 Draft to Send"). Seeing the drafts from that offer, or sending it, ends the wait.
    public var waitsForMac: Bool

    public init(id: String = UUID().uuidString.lowercased(), text: String, createdAt: Date, updatedAt: Date? = nil,
                waitsForMac: Bool = false) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.waitsForMac = waitsForMac
    }

    /// The first line with words in it, trimmed.
    public var title: String {
        lines.first ?? ""
    }

    /// The lines after the title, joined by spaces (a row's second line).
    public var preview: String {
        lines.dropFirst().joined(separator: " ")
    }

    public var isBlank: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var lines: [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

/// Drafts kept on this iPhone for whenever a Mac can take them: Workspaces offers them while every
/// Mac is away, and sends one to a Mac as a new agent chat with the draft in its message box.
///
/// One JSON file per account (another account signed in on this phone never sees them). Writes wait a
/// moment and go as one, and go at once when the app leaves the foreground, so typing never writes
/// per key and a kill in the background loses nothing.
@MainActor
@Observable
public final class PhoneDraftStore {
    /// Newest edit first.
    public private(set) var drafts: [PhoneDraft]
    /// The last write to disk failed (a full disk): the drafts list says so, as a draft written
    /// there would be lost on relaunch.
    public private(set) var lastWriteFailed = false

    /// The most drafts kept: past it the oldest edit goes. A notepad, not an archive.
    public static let limit = 500

    @ObservationIgnored public let url: URL?
    @ObservationIgnored private let writeDelay: Duration
    @ObservationIgnored private var pendingWrite: Task<Void, Never>?
    #if canImport(UIKit)
    @ObservationIgnored private var backgroundObserver: NSObjectProtocol?
    #endif

    /// `url` nil keeps the drafts in memory (sample data, tests).
    public init(url: URL?, writeDelay: Duration = .milliseconds(400)) {
        self.url = url
        self.writeDelay = writeDelay
        let saved = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? Self.decoder.decode([PhoneDraft].self, from: $0) }
        drafts = (saved ?? []).filter { !$0.isBlank }.sorted { $0.updatedAt > $1.updatedAt }
        #if canImport(UIKit)
        if url != nil {
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.flush() }
            }
        }
        #endif
    }

    /// Where an account's drafts live (Application Support). Nil with no account, or an id that is
    /// not a plain name.
    public static func url(account: String?) -> URL? {
        guard let account, !account.isEmpty, account.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            return nil
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("cmux-mobile/phone-drafts/\(account)", isDirectory: true)
            .appendingPathComponent("drafts.json")
    }

    public var count: Int { drafts.count }

    public func draft(_ id: String) -> PhoneDraft? { drafts.first { $0.id == id } }

    /// The drafts written while no Mac was online that still wait to be sent.
    public var waitingCount: Int { drafts.reduce(0) { $0 + ($1.waitsForMac ? 1 : 0) } }

    /// Keeps `text` as draft `id` (a new draft when there is none), newest first. Blank text deletes
    /// it: nothing in it is worth keeping. `waitsForMac` is set on a new draft; an edit keeps the
    /// draft's own mark (a draft written offline and edited later still waits).
    public func save(id: String, text: String, waitsForMac: Bool, now: Date = Date()) {
        let blank = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let index = drafts.firstIndex(where: { $0.id == id }) {
            if blank {
                drafts.remove(at: index)
            } else {
                guard drafts[index].text != text else { return }
                var draft = drafts.remove(at: index)
                draft.text = text
                draft.updatedAt = now
                drafts.insert(draft, at: 0)
            }
        } else {
            guard !blank else { return }
            drafts.insert(PhoneDraft(id: id, text: text, createdAt: now, waitsForMac: waitsForMac), at: 0)
            if drafts.count > Self.limit { drafts.removeLast(drafts.count - Self.limit) }
        }
        scheduleWrite()
    }

    public func delete(_ id: String) {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        drafts.remove(at: index)
        scheduleWrite()
    }

    /// Puts a deleted draft back where its edit time places it (Undo).
    public func restore(_ draft: PhoneDraft) {
        guard self.draft(draft.id) == nil, !draft.isBlank else { return }
        let index = drafts.firstIndex { $0.updatedAt < draft.updatedAt } ?? drafts.endIndex
        drafts.insert(draft, at: index)
        scheduleWrite()
    }

    /// Ends every draft's wait for a Mac (the person saw them with a Mac online), changing nothing
    /// else, their order included.
    public func stopWaiting() {
        guard waitingCount > 0 else { return }
        for index in drafts.indices { drafts[index].waitsForMac = false }
        scheduleWrite()
    }

    /// Writes now (the app leaves the foreground, a test).
    public func flush() {
        pendingWrite?.cancel()
        pendingWrite = nil
        write()
    }

    private func scheduleWrite() {
        guard url != nil else { return }
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self, writeDelay] in
            try? await Task.sleep(for: writeDelay)
            guard !Task.isCancelled else { return }
            self?.write()
        }
    }

    private func write() {
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            #if os(iOS)
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            #else
            let options: Data.WritingOptions = [.atomic]
            #endif
            try Self.encoder.encode(drafts).write(to: url, options: options)
            lastWriteFailed = false
        } catch {
            lastWriteFailed = true
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
