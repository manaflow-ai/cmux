import CmuxNextDesign
import Foundation

extension WorkspaceHoverCardContent {
    /// Whether this content already has at least one built-in detail row without consulting the timeline.
    var hasInlineDetails: Bool {
        Strings.activity(activity) != nil || age != nil || stats != nil || facts.contains { $0.kind != "machine" }
    }

    /// Fast-path collapsed card content built purely from in-memory workspace state (zero Rust FFI, zero
    /// timeline reads) when details are collapsed and no port parsing or empty-detail probing is needed.
    /// Returns nil when Rust rules are needed to parse ports or determine whether any hidden detail exists.
    static func makeCollapsed(_ workspace: SidebarWorkspace, machine: SidebarMachine?, now: Date,
                              options: WorkspaceHoverCardOptions,
                              tone: @MainActor (SidebarMachine.Status) -> HoverCardTone = connectionTone) -> Self? {
        if options.showsPorts, let ports = workspace.ports, !ports.isEmpty { return nil }
        let age = workspace.lastActivity.flatMap { Self.age(since: $0, now: now) }
        guard age != nil || Strings.activity(workspace.activity) != nil else { return nil }
        let remote = machine.flatMap { $0.kind == .local ? nil : $0 }
        let host = remote.map { remote in
            Fact(icon: hostIcon(remote), text: remote.kind == .cloud ? Strings.hoverCloud : remote.name,
                 mark: remote.kind == .cloud ? nil : machineSymbol(remote) ?? "globe", kind: "machine",
                 accessory: .dot(tone(remote.status)), machine: remote.name)
        }
        return WorkspaceHoverCardContent(
            title: workspace.title, icon: remote.map(hostIcon) ?? workspace.kind.iconName, age: age, facts: [],
            host: host, activity: workspace.activity, activityStyle: workspace.activityStyle, options: options)
    }
}
