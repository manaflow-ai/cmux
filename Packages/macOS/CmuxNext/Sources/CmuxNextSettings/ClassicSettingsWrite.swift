import CmuxNextCompat
import Foundation
import os

extension SettingsSchema {
    /// `value` at `path` as the writes the settings' owner takes: an object around settings becomes one write per
    /// setting (and per key no setting holds), a setting's own value stays whole even when it is an object.
    static func byOwnKey(_ value: JSONValue, at path: [String]) -> [(path: [String], value: JSONValue)] {
        guard case .object(let members) = value, descriptor(for: path) == nil,
              all.contains(where: { $0.path.count > path.count && $0.path.starts(with: path) }) else { return [(path, value)] }
        return members.sorted { $0.key < $1.key }.flatMap { byOwnKey($0.value, at: path + [$0.key]) }
    }
}

/// Classic's settings go in as many at once as the settings' owner takes. It refuses a whole write for one value it
/// does not take (``SettingsEditRefusal``), so a refused one goes in halves until only that value is left out, with its
/// key in the log. Any other error ends the import, which the next launch tries again.
extension CmuxConfigFile {
    private static let classicLog = Logger(subsystem: "com.cmuxterm.app.next", category: "settings")

    /// ``setUnset(_:)`` without the values the owner refuses.
    func setUnsetAccepted(_ values: [(path: [String], value: JSONValue)]) async throws -> [[String]] {
        try await acceptedParts(of: values, keys: { [$0.path] }) { try await self.setUnset($0) }.flatMap { $0 }
    }

    /// `migrate.classic`'s edits by move: a classic key's new value, then its removal. A move the owner refuses leaves
    /// the classic key where it is.
    static func keyMoves(_ edits: [JSONValue]) -> [[(path: [String], value: JSONValue?)]] {
        var moves: [[(path: [String], value: JSONValue?)]] = [[]]
        for edit in edits {
            let value = edit["value"].flatMap { $0 == .null ? JSONValue?.none : $0 }
            moves[moves.count - 1].append(((edit["path"]?.arrayValue ?? []).compactMap(\.stringValue), value))
            if value == nil { moves.append([]) }
        }
        return moves.filter { !$0.isEmpty }
    }

    /// ``apply(_:)`` of the edits that belong together (``keyMoves(_:)``), without the groups the owner refuses.
    /// Returns how many it wrote.
    func applyAccepted(_ groups: [[(path: [String], value: JSONValue?)]]) async throws -> Int {
        try await acceptedParts(of: groups, keys: { $0.map(\.path) }) { part in
            try await self.apply(part.flatMap { $0 })
            return part.count
        }.reduce(0, +)
    }

    /// What `write` answered for each part of `items` it took.
    private func acceptedParts<Item, Answer>(
        of items: [Item], keys: (Item) -> [[String]], write: ([Item]) async throws -> Answer
    ) async throws -> [Answer] {
        guard let first = items.first else { return [] }
        do {
            return [try await write(items)]
        } catch let error as any SettingsEditRefusal where error.refusesEdit {
            guard items.count > 1 else {
                let refused = keys(first).map { $0.joined(separator: ".") }.joined(separator: ", ")
                Self.classicLog.error("classic setting refused: \(refused, privacy: .public)")
                return []
            }
            let half = items.count / 2
            return try await acceptedParts(of: Array(items[..<half]), keys: keys, write: write)
                + acceptedParts(of: Array(items[half...]), keys: keys, write: write)
        }
    }
}
