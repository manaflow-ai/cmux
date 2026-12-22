import Foundation

/// The destinations the person shared to last, newest first, kept in the App Group by the extension.
public struct ShareRecents: Codable, Sendable, Equatable {
    public static let limit = 4

    public struct Entry: Codable, Sendable, Equatable {
        public var id: String
        public var at: Date

        public init(id: String, at: Date) {
            self.id = id
            self.at = at
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    /// `id` first, once.
    public mutating func record(_ id: String, at date: Date = Date()) {
        entries.removeAll { $0.id == id }
        entries.insert(Entry(id: id, at: date), at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
    }

    public var ids: [String] { entries.map(\.id) }
}

public struct ShareRecentsStore: Sendable {
    public let file: URL

    public init(directory: URL) {
        file = directory.appendingPathComponent("ShareRecents.json")
    }

    public func read() -> ShareRecents {
        (try? Data(contentsOf: file)).flatMap { try? ShareFiles.decoder.decode(ShareRecents.self, from: $0) } ?? ShareRecents()
    }

    public func record(_ id: String, at date: Date = Date()) {
        var recents = read()
        recents.record(id, at: date)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? ShareFiles.encoder.encode(recents).write(to: file, options: ShareFiles.untilFirstUnlock)
    }

    public func remove() {
        try? FileManager.default.removeItem(at: file)
    }
}

/// The picker's sections: Recents (when nothing is searched), Chief, Agents, Terminals. Each
/// destination shows once; agents and terminals by their latest activity, then title.
public struct ShareDirectory: Sendable, Equatable {
    public enum Section: String, Sendable, Equatable, CaseIterable {
        case chief, recents, agents, terminals
    }

    public struct Group: Sendable, Equatable, Identifiable {
        public var section: Section
        public var destinations: [ShareDestination]
        public var id: Section { section }
    }

    public var sections: [Group]

    /// The destinations to show for `query`, with the recents first while the query is empty.
    public init(destinations: [ShareDestination], recents: ShareRecents, query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = destinations.filter { $0.matches(trimmed) }
        var shown = Set<String>()
        var sections: [Group] = []
        // Chief first, always: the share sheet's default destination (Aziz, 2026-12-21), never
        // repeated under Recents.
        let chiefs = matching.filter { $0.kind == .chief }
        if !chiefs.isEmpty {
            sections.append(Group(section: .chief, destinations: chiefs))
            shown.formUnion(chiefs.map(\.id))
        }
        if trimmed.isEmpty {
            let byID = Dictionary(matching.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let recent = recents.ids.compactMap { byID[$0] }.filter { !shown.contains($0.id) }
            if !recent.isEmpty {
                sections.append(Group(section: .recents, destinations: recent))
                shown.formUnion(recent.map(\.id))
            }
        }
        func ordered(_ kind: ShareDestination.Kind) -> [ShareDestination] {
            matching.filter { $0.kind == kind && !shown.contains($0.id) }.sorted { a, b in
                switch (a.activityAt, b.activityAt) {
                case let (x?, y?) where x != y: return x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: return a.title.localizedStandardCompare(b.title) == .orderedAscending
                }
            }
        }
        for (section, kind) in [(Section.agents, ShareDestination.Kind.agent), (.terminals, .terminal)] {
            let list = ordered(kind)
            if !list.isEmpty { sections.append(Group(section: section, destinations: list)) }
        }
        self.sections = sections
    }

    public var isEmpty: Bool { sections.isEmpty }

    /// The workspaces with a chat or terminal to send to, in the snapshot's order (most recently
    /// active first), each with its chats then its terminals: the picker's Workspaces list.
    public static func workspaces(_ destinations: [ShareDestination]) -> [ShareWorkspace] {
        var order: [String] = []
        var byID: [String: ShareWorkspace] = [:]
        for destination in destinations where destination.kind != .chief {
            guard let workspaceID = destination.workspaceID else { continue }
            let id = "\(destination.macID ?? ""):\(workspaceID)"
            if byID[id] == nil {
                order.append(id)
                byID[id] = ShareWorkspace(id: id, title: destination.workspaceTitle ?? destination.title,
                                          icon: destination.workspaceIcon, place: destination.workspacePlace,
                                          macID: destination.macID, macName: destination.macName,
                                          activityAt: destination.activityAt, agents: [], terminals: [])
            }
            if destination.kind == .agent { byID[id]?.agents.append(destination) } else { byID[id]?.terminals.append(destination) }
        }
        return order.compactMap { byID[$0] }
    }

    /// Every destination in the order shown.
    public var all: [ShareDestination] { sections.flatMap(\.destinations) }
}

/// One workspace in the picker: a row like the Workspaces list's, opening to its agent chats and
/// terminals (CLI agents run in terminals).
public struct ShareWorkspace: Sendable, Equatable, Identifiable, Hashable {
    public var id: String
    public var title: String
    public var icon: String?
    public var place: String?
    public var macID: String?
    public var macName: String?
    public var activityAt: Date?
    public var agents: [ShareDestination]
    public var terminals: [ShareDestination]

    public var all: [ShareDestination] { agents + terminals }
    /// The row's second line, as the Workspaces list's: branch or folder, then the Mac.
    public var detail: String { [place, macName].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ") }
}
