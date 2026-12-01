import CmuxNextDesign
import CmuxNextIcons
package import Foundation

/// The saved identity and appearance of a workspace row, and what sets its height and its Done fold: the
/// second line's facts, the reported status block, the progress bar and the task status. A relaunch's first
/// frame lays each row out as its live row will, so the live tree's arrival moves no row (Leo 2026-11-07:
/// "Like, it was already loaded, and then it flickered."). Each saved text is cut to `textLimit` characters
/// (a row draws one line of each) and the status block to the lines a row draws; the rest arrives from the daemon.
package nonisolated struct SidebarWorkspaceSnapshot: Codable, Hashable, Sendable {
    package var id: String
    package var machineID: String
    package var title: String
    /// `harness`, `browser` or `terminal`; absent in older snapshots.
    package var kind: String?
    /// The agent brand whose mark is the row's type glyph; absent in older snapshots.
    package var kindBrand: String?
    /// `symbol:<name>`, `swatch:<color>`, `emoji:<text>`, or `page:` for a page's favicon slot (restored as its globe).
    package var icon: String?
    package var iconTint: String?
    /// The workspace's own color, for a filled or railed row; absent in older snapshots.
    package var color: String?
    /// The row's second-line facts (`WorkspaceRowContent.text(of:in:now:)`); each absent in older snapshots.
    package var directory: String?
    package var branch: String?
    package var process: String?
    package var status: String?
    package var ports: String?
    package var pullRequest: String?
    package var notificationText: String?
    package var lastActivity: Date?
    /// The row's chat's last change (`SidebarWorkspace.chatActivity`); absent in older snapshots.
    package var chatActivity: Date?
    /// The description's first line: an expanded row's second line.
    package var descriptionLine: String?
    /// `WorkspaceRowKind`'s raw value: which per-kind row settings apply.
    package var rowKind: String?
    /// The bar's fraction and its error state, saved only when the row draws a bar.
    package var progress: Double?
    package var progressIsError: Bool?
    /// `SidebarTaskStatus`'s raw value: a Done row restores inside the Done fold.
    package var taskStatus: String?
    /// The status block's lines; absent when nothing is reported.
    private var reported: Reported?

    /// The longest saved text: a row draws one truncated line of each.
    static let textLimit = 200

    /// What the status block draws (`SidebarWorkspaceStatus.lines`): the drawn entries, how many more
    /// fold into "N more", the log line and the progress label. Icons and images arrive live.
    private nonisolated struct Reported: Codable, Hashable, Sendable {
        var entries: [Entry]?
        var hiddenEntries: Int?
        var log: String?
        var logLevel: String?
        var progressLabel: String?

        nonisolated struct Entry: Codable, Hashable, Sendable {
            var key: String
            var text: String
        }

        /// The status block's lines as the `sidebar_snapshot` rules read them (`save_reported`, `restore_reported`).
        private struct Wire: Codable {
            var entries: [Entry]; var log: String?; var log_level: String?; var progress_label: String?
        }
        private struct Request: Encodable { var rule: String; var status: Wire?; var visible: Int?; var reported: Reported? }
        private struct Reply: Decodable { var reported: Reported?; var status: Wire? }

        /// What `status` saves: the drawn entries and labels cut, the count of the rest; nil when it draws nothing.
        static func saving(_ status: SidebarWorkspaceStatus) -> Reported? {
            let wire = Wire(entries: status.entries.map { Entry(key: $0.key, text: $0.text) }, log: status.log?.text,
                            log_level: status.log?.level.rawValue, progress_label: status.progressLabel)
            let request = Request(rule: "save_reported", status: wire, visible: SidebarWorkspaceStatus.visibleEntryLimit)
            return RustSidebarClient.call("sidebar_snapshot", request, as: Reply.self)?.reported
        }

        /// The saved block as the row draws it: blank entries stand for the folded ones (its "N more" line counts
        /// them), an unknown log level reads info; nil when it draws nothing.
        var status: SidebarWorkspaceStatus? {
            let request = Request(rule: "restore_reported", reported: self)
            guard let wire = RustSidebarClient.call("sidebar_snapshot", request, as: Reply.self)?.status else { return nil }
            let level = wire.log_level.flatMap(SidebarWorkspaceStatus.LogLevel.init(rawValue:)) ?? .info
            return SidebarWorkspaceStatus(entries: wire.entries.map { SidebarWorkspaceStatus.Entry(key: $0.key, text: $0.text) },
                                          log: wire.log.map { SidebarWorkspaceStatus.LogLine(level: level, text: $0) },
                                          progressLabel: wire.progress_label)
        }
    }

    package init(id: String, machineID: String, title: String, kind: String? = nil,
                 kindBrand: String? = nil, icon: String? = nil, iconTint: String? = nil, color: String? = nil) {
        self.id = id
        self.machineID = machineID
        self.title = title
        self.kind = kind
        self.kindBrand = kindBrand
        self.icon = icon
        self.iconTint = iconTint
        self.color = color
    }

    /// What `row` shows that a relaunch draws in its first frame. A page's favicon (or its globe) is saved as the
    /// page slot alone: the restored row draws the globe in the icon column, so its title starts where it stays and
    /// the live favicon replaces the globe in place.
    package init(row ws: SidebarWorkspace) {
        var icon: String?
        var tint: String?
        switch ws.icon {
        case let .symbol(name, color)?:
            icon = "symbol:" + name
            tint = color?.rawValue
        case let .swatch(color)?: icon = "swatch:" + color.rawValue
        case let .emoji(text, chip)?:
            icon = "emoji:" + text
            tint = chip?.rawValue
        // Off a page row, a favicon is the workspace's own image or SVG icon: its loading symbol keeps the column.
        // A row whose focused tab is a page (beside a chat or terminal) shows that page's favicon.
        case .favicon? where ws.kind != .browser && !Self.focusesPage(ws): icon = "symbol:photo"
        case let .page(name)?: icon = Self.pageIcon + name.rawValue
        case .favicon?, .pagePlaceholder?: icon = Self.pageIcon
        case nil: break
        }
        self.init(id: ws.id.rawValue, machineID: ws.machineID.rawValue, title: ws.title,
                  kind: ws.kind.rawValue, kindBrand: ws.kindBrand, icon: icon, iconTint: tint, color: ws.color?.rawValue)
        directory = Self.cut(ws.directory)
        branch = Self.cut(ws.branch)
        process = Self.cut(ws.process)
        status = Self.cut(ws.status)
        ports = Self.cut(ws.ports)
        pullRequest = Self.cut(ws.pullRequest)
        notificationText = Self.cut(ws.notificationText)
        lastActivity = ws.lastActivity
        chatActivity = ws.chatActivity
        descriptionLine = Self.cut(WorkspaceRowContent.descriptionLine(ws))
        rowKind = ws.rowKind == ws.kind.rowKind ? nil : ws.rowKind.rawValue
        if let bar = ws.progress, bar.value != nil || bar.isError {
            progress = bar.value
            progressIsError = bar.isError ? true : nil
        }
        taskStatus = ws.taskStatus?.rawValue
        reported = ws.reported.flatMap(Reported.saving)
    }

    /// The saved row, `.stale` until the live tree replaces it.
    package var restoredRow: SidebarWorkspace {
        var row = SidebarWorkspace(
            id: WorkspaceID(id), machineID: MachineID(machineID), title: title, directory: directory, branch: branch,
            process: process, status: status, ports: ports, pullRequest: pullRequest, lastActivity: lastActivity,
            rowKind: rowKind.flatMap(WorkspaceRowKind.init(rawValue:)),
            icon: icon.flatMap { Self.icon($0, tint: iconTint) }, color: color.flatMap(GroupColor.init(rawValue:)),
            kind: SidebarWorkspaceKind(rawValue: kind ?? "terminal") ?? .terminal,
            kindBrand: kindBrand, progress: progress != nil || progressIsError == true
                ? SidebarProgress(value: progress, isError: progressIsError ?? false) : nil,
            rowState: .stale)
        row.notificationText = notificationText
        row.chatActivity = chatActivity
        row.workspaceDescription = descriptionLine
        row.taskStatus = taskStatus.flatMap(SidebarTaskStatus.init(rawValue:))
        row.reported = reported?.status
        return row
    }

    /// The row with only what places it: identity, title, icon, color, kind and Done fold. The second line's
    /// facts, the status block and the progress bar go; the restored row draws one line until the live tree
    /// arrives. What a snapshot over its file's size limit keeps (`SidebarSnapshotDocument.fitted`).
    package var compacted: SidebarWorkspaceSnapshot {
        var row = SidebarWorkspaceSnapshot(id: id, machineID: machineID, title: title, kind: kind, kindBrand: kindBrand,
                                           icon: icon, iconTint: iconTint, color: color)
        row.rowKind = rowKind
        row.taskStatus = taskStatus
        return row
    }

    /// `text` cut to `textLimit` characters; nil when empty.
    static func cut(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text.count > textLimit ? String(text.prefix(textLimit)) : text
    }

    /// The saved icon of a row that showed a page's favicon or its placeholder globe.
    static let pageIcon = "page:"

    /// Whether `row`'s focused tab is a page, whose favicon is then the row's icon (`SidebarMapping.faceRow`).
    static func focusesPage(_ row: SidebarWorkspace) -> Bool {
        guard let focused = row.focusedTab else { return false }
        return row.tabs.first { $0.id == focused }?.kind == .browser
    }

    private static func icon(_ value: String, tint: String?) -> WorkspaceIcon? {
        if value == pageIcon { return .pagePlaceholder }
        guard let colon = value.firstIndex(of: ":") else { return nil }
        let kind = value[..<colon]
        let rest = String(value[value.index(after: colon)...])
        switch kind {
        case "symbol": return .symbol(rest, tint: tint.flatMap(GroupColor.init(rawValue:)))
        case "swatch": return GroupColor(rawValue: rest).map(WorkspaceIcon.swatch)
        case "emoji": return .emoji(rest, chip: tint.flatMap(GroupColor.init(rawValue:)))
        // A cmux page's own icon (`WorkspaceIcon.page`): a Cloud desktop restores with its cloud, not the globe.
        case "page": return .page(IconName(rest))
        default: return nil
        }
    }
}
