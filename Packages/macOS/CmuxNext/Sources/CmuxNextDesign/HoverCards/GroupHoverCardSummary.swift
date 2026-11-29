public import Foundation
public import CmuxNextDesignTokens
internal import CCmuxLayoutReducerFFI

/// What a group's hover card says: its title and one block of lines per shown section, in the
/// order `GroupHoverCardOptions` picks. The sidebar's group headers and the tab strip's group chips
/// build it from their members, and `GroupHoverCardView` draws it. Which blocks and lines show is the
/// Rust `group_hover_summary` op (cmux-layout-reducer group_hover_summary.rs); Swift keeps the words.
public nonisolated struct GroupHoverCardSummary: Sendable, Hashable {
    /// The kind of group, for the member count's noun.
    public enum Kind: Sendable, Hashable {
        case workspaceGroup, tabGroup
    }

    /// The status line's color, mapped to a `HoverCardTone` where the card draws it (that type is
    /// main-actor isolated; this summary is built anywhere).
    public enum Tone: String, Sendable, Hashable {
        case secondary, working, attention, danger
    }

    /// One shown section and its lines (never empty).
    public struct Block: Sendable, Hashable {
        public var section: GroupHoverCardOptions.Section
        public var lines: [String]
        /// The status block's tone: working, waiting or failed when one member is.
        public var tone: Tone
    }

    public var title: String
    public var blocks: [Block]

    /// Every line the card shows, the title first (tests, accessibility, `debug.hover_cards`).
    public var lines: [String] { [title] + blocks.flatMap(\.lines) }

    /// The summary of `members` as `options` asks for it, at `now`.
    /// - Parameters:
    ///   - title: The group's name (the caller supplies a default for an unnamed group).
    ///   - kind: Workspace group or tab group: the count reads "Workspaces" or "Tabs".
    ///   - members: The members in group order.
    ///   - options: Which sections show and in what order.
    ///   - now: The time ages are measured from.
    public static func make(title: String, kind: Kind, members: [GroupHoverCardMember],
                            options: GroupHoverCardOptions, now: Date) -> Self {
        let request = Wire.Request(
            members: members.map { Wire.Member(title: $0.title, activity: "\($0.activity)", unread: $0.unread,
                                               last_activity: $0.lastActivity?.timeIntervalSinceReferenceDate,
                                               branch: $0.branch, ports: $0.ports) },
            sections: options.sections.map(\.rawValue), max_members: options.maxMembers,
            now: now.timeIntervalSinceReferenceDate)
        guard let reply = Wire.call(request) else { return Self(title: title, blocks: []) }
        let blocks = reply.blocks.compactMap { block -> Block? in
            guard let section = GroupHoverCardOptions.Section(rawValue: block.section) else { return nil }
            return Block(section: section, lines: block.lines.map { words($0, kind) }, tone: Tone(rawValue: block.tone) ?? .secondary)
        }
        return Self(title: title, blocks: blocks)
    }

    /// One Rust line in the app's localized words.
    private static func words(_ line: Wire.Line, _ kind: Kind) -> String {
        let count = line.count ?? 0
        let listed = (line.listed ?? "") + ((line.more ?? 0) > 0 ? " " + GroupHoverCardStrings.more(line.more ?? 0) : "")
        switch line.line {
        case "status":
            let parts = (line.parts ?? []).map { part in
                switch part.kind {
                case "working": GroupHoverCardStrings.working(part.count)
                case "waiting": GroupHoverCardStrings.waiting(part.count)
                case "failed": GroupHoverCardStrings.failed(part.count)
                default: GroupHoverCardStrings.unread(part.count)
                }
            }
            return parts.isEmpty ? GroupHoverCardStrings.allIdle : parts.joined(separator: " \u{00B7} ")
        case "count": return GroupHoverCardStrings.count(kind, count)
        case "member": return "\u{2022} " + (line.title ?? "")
        case "more": return GroupHoverCardStrings.more(count)
        case "latest":
            let age = line.just_now == true ? GroupHoverCardStrings.justNow
                : ageFormatter.string(from: line.age_seconds ?? 0) ?? GroupHoverCardStrings.justNow
            return GroupHoverCardStrings.latest(line.title ?? "", age: age)
        case "branches": return GroupHoverCardStrings.branches(listed)
        default: return GroupHoverCardStrings.ports(listed)
        }
    }

    private static let ageFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.weekOfMonth, .day, .hour, .minute]
        return formatter
    }()

    /// "12m", "5h"; "Just now" under a minute.
    static func age(since date: Date, now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        guard seconds >= 60 else { return GroupHoverCardStrings.justNow }
        return ageFormatter.string(from: seconds) ?? GroupHoverCardStrings.justNow
    }
}

/// The wire of the `group_hover_summary` op of `cmux_layout_reducer_json` (the Rust structs' field names).
private nonisolated enum Wire {
    struct Member: Encodable {
        var title: String, activity: String, unread: Int, last_activity: Double?, branch: String?, ports: String?
    }
    struct Request: Encodable { var members: [Member], sections: [String], max_members: Int, now: Double }
    struct Part: Decodable { var kind: String; var count: Int }
    struct Line: Decodable {
        var line: String, parts: [Part]?, count: Int?, title: String?, age_seconds: Double?, just_now: Bool?
        var listed: String?, more: Int?
    }
    struct Block: Decodable { var section: String; var tone: String; var lines: [Line] }
    struct Reply: Decodable { var blocks: [Block] }

    /// The op's reply, or nil when Rust refuses the request.
    static func call(_ request: Request) -> Reply? {
        guard let data = try? JSONEncoder().encode(request) else { return nil }
        var capacity = 4096
        for _ in 0..<2 {
            var output = [UInt8](repeating: 0, count: capacity)
            var length = 0
            let code: Int32 = data.withUnsafeBytes { bytes in
                "group_hover_summary".withCString { op in
                    output.withUnsafeMutableBytes { out in
                        cmux_layout_reducer_json(bytes.bindMemory(to: UInt8.self).baseAddress, data.count, op,
                                                 out.bindMemory(to: UInt8.self).baseAddress, out.count, &length)
                    }
                }
            }
            if code == CMUX_LAYOUT_REDUCER_ERR_BUFFER, length > capacity { capacity = length; continue }
            guard code == CMUX_LAYOUT_REDUCER_OK, length <= capacity else { return nil }
            return try? JSONDecoder().decode(Reply.self, from: Data(output.prefix(length)))
        }
        return nil
    }
}
