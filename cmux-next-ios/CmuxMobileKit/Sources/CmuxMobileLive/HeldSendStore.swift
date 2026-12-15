import CmuxMobileAgentChat
import CryptoKit
import Foundation

/// Keep sends while offline (always on, no setting): a chat's sends that have not ended yet (held
/// for the link, or written and awaiting their turn), kept in one JSON
/// file per chat so they survive an app kill (Leo, 2026-12-01: "you can just type and you can
/// just send"). The file is replaced whole (atomic write) and removed when nothing is left.
struct HeldSendStore {
    /// One send not ended yet.
    struct Entry: Codable, Equatable {
        var promptID: String
        var text: String
        var steer: Bool
        /// The wall clock's milliseconds at the tap: the order the sends go in.
        var tappedMs: Double
        /// What is written; nil for a send with attachments (their bytes are not kept).
        var blocks: [JSONValue]?
    }

    let url: URL
    private(set) var entries: [Entry] = []

    /// The chat's file beside the app's other kept data; nil without an account.
    init?(accountID: String, macID: String, sessionID: String, directory: URL? = nil) {
        guard !accountID.isEmpty, !macID.isEmpty, !sessionID.isEmpty,
              let key = try? JSONEncoder().encode([accountID, macID, sessionID]),
              let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let name = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        url = base.appendingPathComponent("HeldSends", isDirectory: true).appendingPathComponent(name + ".json")
    }

    /// What a previous run kept, oldest tap first.
    mutating func load() -> [Entry] {
        guard let data = try? Data(contentsOf: url),
              let read = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        entries = read.sorted { $0.tappedMs < $1.tappedMs }
        return entries
    }

    /// Keeps `entry` (replacing the one with its id).
    mutating func put(_ entry: Entry) {
        if let index = entries.firstIndex(where: { $0.promptID == entry.promptID }) {
            guard entries[index] != entry else { return }
            entries[index] = entry
        } else {
            entries.append(entry)
        }
        save()
    }

    /// The send ended (answered, or given back to the composer).
    mutating func remove(_ promptID: String) {
        guard let index = entries.firstIndex(where: { $0.promptID == promptID }) else { return }
        entries.remove(at: index)
        save()
    }

    private func save() {
        let files = FileManager.default
        guard !entries.isEmpty else {
            try? files.removeItem(at: url)
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
