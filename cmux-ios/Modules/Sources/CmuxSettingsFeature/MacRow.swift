import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// One Mac on the Devices page: the link's dot in the icon column, the name (with its tag when
/// another Mac has the same name), then what the link is doing.
struct MacRow: View {
    let value: MacRowValue
    let requestRemoval: @MainActor (Mac) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var dotSize: CGFloat = Sizing.statusDot
    /// About half the name's cap height: the dot's center above the name's baseline.
    @ScaledMetric(relativeTo: .body) private var dotLift: CGFloat = Spacing.tight

    var body: some View {
        let mac = value.mac
        let lift = dotLift
        GutterRow(.grouped, alignment: .firstTextBaseline) {
            // 8 pt at Large, growing with the text up to 16 pt; centered on the name's line, not on
            // the block of lines (the offset from the baseline is about half the cap height).
            StatusDot(MacLinkWords.dot(for: mac.link), size: min(dotSize, Sizing.statusDotMax))
                .motion(Motion.snap, value: mac.link)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + lift }
        } content: {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                if typeSize.isAccessibilitySize {
                    // The tag on its own line: beside the name it would squeeze the name into one
                    // word per line.
                    UnbrokenText(mac.name)
                    if let tag = value.tag { MacNameTag(tag) }
                } else {
                    HStack(spacing: Spacing.tight) {
                        Text(verbatim: mac.name).font(Typeface.rowTitle).foregroundStyle(Palette.label)
                        if let tag = value.tag { MacNameTag(tag) }
                    }
                }
                // "Last seen 2h ago" follows the clock.
                TimelineView(.everyMinute) { context in
                    Text(verbatim: MacLinkWords.status(for: mac, now: context.date))
                        .font(Typeface.meta)
                        .foregroundStyle(Palette.label2)
                }
                if let detail = MacLinkWords.detail(for: mac) {
                    Text(verbatim: detail).font(Typeface.meta).foregroundStyle(Palette.label2).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .opacity(value.isRemoving ? Dimming.leaving : 1)
        .contentShape(.rect)
        .contextMenu {
            if !value.isRemoving {
                Button("Remove Mac", systemImage: "trash", role: .destructive) { requestRemoval(mac) }
            }
        }
        .accessibilityElement(children: .combine)
        // By id: same-name Macs stay distinct for tests.
        .accessibilityIdentifier("settings.pairedMacs.\(mac.id)")
    }
}

/// What a Mac's link reads as: its dot and its words.
enum MacLinkWords {
    static func dot(for link: MacLink) -> StatusDot.Kind {
        switch link {
        case .connected: .online
        case .connecting, .waitingForApproval: .working
        case .trouble: .failed
        case .offline: .offline
        }
    }

    /// The line under the name: presence, then this iPhone's own connection.
    static func status(for mac: Mac, now: Date = .now) -> String {
        switch mac.link {
        case .connected: "Online"
        case .connecting: "Online · Connecting…"
        case .waitingForApproval: "Online · Not connected"
        case .trouble: "Online · Can't connect"
        case .offline: lastSeen(mac.lastSeen, now: now)
        }
    }

    /// A second line that says what to do or why, when the link has one.
    static func detail(for mac: Mac) -> String? {
        switch mac.link {
        case .waitingForApproval: "Approve this iPhone on \(mac.name)"
        case let .trouble(reason): reason.isEmpty ? nil : reason
        case .connected, .connecting, .offline: nil
        }
    }

    /// "Last seen 2h ago" for an offline Mac; "Offline" when it was never seen.
    static func lastSeen(_ date: Date?, now: Date = .now, calendar: Calendar = .current) -> String {
        guard let date else { return "Offline" }
        let value = compact(date, now: now, calendar: calendar)
        if value == "now" { return "Last seen just now" }
        return value.count <= 4 ? "Last seen \(value) ago" : "Last seen \(value)"
    }

    /// "now", "4m", "3h", "2d", then a short date.
    static func compact(_ date: Date, now: Date, calendar: Calendar) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86_400: return "\(Int(seconds / 3600))h"
        case ..<(7 * 86_400): return "\(Int(seconds / 86_400))d"
        default:
            var style = Date.FormatStyle(date: .numeric, time: .omitted)
            style.calendar = calendar
            return date.formatted(style)
        }
    }
}

/// Tells apart Macs that share a name ("Ada's MacBook Pro" twice). Only a Mac whose name collides
/// with another's gets a tag: the end of its id, at least four characters, longer only when two
/// colliding ids end alike.
struct MacNameTags: Equatable, Sendable {
    let tags: [Mac.ID: String]

    init(_ macs: [Mac]) {
        var seen = Set<Mac.ID>()
        let unique = macs.filter { seen.insert($0.id).inserted }
        let groups = Dictionary(grouping: unique) { Self.key($0.name) }
        var tags: [Mac.ID: String] = [:]
        for group in groups.values where group.count > 1 {
            let ids = group.map(\.id)
            for (id, tag) in zip(ids, Self.suffixes(ids)) { tags[id] = tag }
        }
        self.tags = tags
    }

    func tag(for id: Mac.ID) -> String? { tags[id] }

    /// "Ada's MacBook Pro 3F2A" for a colliding name, else the name.
    func displayName(_ mac: Mac) -> String {
        guard let tag = tags[mac.id] else { return mac.name }
        return "\(mac.name) \(tag)"
    }

    /// Names that differ only by case or surrounding spaces read the same.
    static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The shortest id endings (at least four characters, letters and digits only, uppercased)
    /// that differ across `ids`; an id too short for that is used whole.
    static func suffixes(_ ids: [String]) -> [String] {
        let cleaned = ids.map { id in
            let characters = id.uppercased().filter { $0.isLetter || $0.isNumber }
            return characters.isEmpty ? id.uppercased() : characters
        }
        let longest = cleaned.map(\.count).max() ?? 0
        var length = 4
        while length < longest {
            let tags = cleaned.map { String($0.suffix(length)) }
            if Set(tags).count == tags.count { return tags }
            length += 1
        }
        return cleaned.map { String($0.suffix(max(length, 4))) }
    }
}

/// What the remove-Mac confirmation says: what removal does, and how the Mac comes back.
enum MacRemovalCopy {
    static func explanation(_ mac: Mac, displayName: String) -> String {
        var parts = ["\(displayName) leaves the Mac list on all your devices, and this iPhone forgets its saved workspaces."]
        if mac.link.isConnected || mac.link == .connecting { parts.append("This iPhone disconnects from it now.") }
        if mac.link.isOnline {
            parts.append("It's online, so cmux on that Mac can add it back. To keep it off, turn off Settings → Mobile on that Mac.")
        } else {
            parts.append("To use it again, sign in to cmux on that Mac or turn on Settings → Mobile there.")
        }
        return parts.joined(separator: " ")
    }
}
