import Foundation

/// A fold as the layout cache keeps it (`Sidebar.open_folds`): `kind|section|group|folder`, the section as `p`, `m:<id>`
/// or `c:<id>`. Open folds are this window's look and never reach the daemon, so before the cache kept them a relaunch
/// closed every Done, Settled, Archived and "Show N more" list the person had open.
nonisolated extension SidebarDoneFoldID {
    private static let separator: Character = "\u{1F}"

    public var cacheKey: String {
        let sectionKey: String = switch section {
        case .pinned: "p"
        case let .machine(id): "m:" + id.rawValue
        case let .custom(id): "c:" + id
        }
        return [kind.rawValue, sectionKey, group?.rawValue ?? "", folder ?? ""].joined(separator: String(Self.separator))
    }

    public init?(cacheKey: String) {
        let parts = cacheKey.split(separator: Self.separator, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, let kind = Kind(rawValue: parts[0]) else { return nil }
        let section: SectionID
        if parts[1] == "p" { section = .pinned }
        else if parts[1].hasPrefix("m:") { section = .machine(MachineID(String(parts[1].dropFirst(2)))) }
        else if parts[1].hasPrefix("c:") { section = .custom(String(parts[1].dropFirst(2))) }
        else { return nil }
        self.init(section: section, group: parts[2].isEmpty ? nil : GroupID(parts[2]), kind: kind, folder: parts[3].isEmpty ? nil : parts[3])
    }
}
