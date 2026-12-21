#if os(iOS)
import CmuxMobileModel
import Foundation

extension WorkspaceRow {
    /// What VoiceOver says for a row: its name, pinned, archived, its color, line 2's words and its time. One
    /// function for the SwiftUI row and the Metal list's (`WorkspacesMetalSnapshotBuilder`).
    static func spoken(_ workspace: Workspace, status: WorkspaceStatus, macName: String?, now: Date) -> String {
        var parts = [workspace.title]
        if workspace.isPinnedAnywhere { parts.append("pinned") }
        if workspace.isArchived { parts.append("archived") }
        if let color = WorkspaceColor(stored: workspace.colorHex) { parts.append(color.title) }
        parts.append(contentsOf: StatusLine.words(workspace, status: status, macName: macName))
        if workspace.hasActivityTime, status != .creating {
            parts.append(RelativeStamp(now: now).spoken(for: workspace.lastActivityAt))
        }
        return parts.joined(separator: ", ")
    }
}

extension StatusLine {
    /// Line 2 as the SwiftUI `StatusLine` draws it: an emphasized lead in the primary ink and semibold, and the
    /// rest in the secondary ink, joined by " · " (the Metal list draws the same two runs).
    static func pieces(_ workspace: Workspace, status: WorkspaceStatus, macName: String?)
        -> (lead: String?, rest: String?, shimmers: Bool) {
        let tab = workspace.agentTab(for: status)
        let agentName = tab?.agentName
        let task = tab?.task
        switch status {
        case .needsYou:
            return (tab?.waitingPhrase ?? "Needs you", task, false)
        case .working:
            // One run under the shimmer: "Codex is working · Fix pricing page".
            let working = agentName.map { "\($0) is working" } ?? "Working"
            return (nil, [working, task].compactMap(\.self).joined(separator: " · "), true)
        case .done:
            return (doneWord, task.map { "\(agentName ?? "Agent"): \($0)" }, false)
        case .creating:
            return (nil, workspace.directory.isEmpty ? "Creating…" : directoryName(workspace.directory), false)
        case .idle, .offline:
            return (nil, place(workspace, macName: macName), false)
        }
    }

    /// "Done", as line 2 says it.
    static var doneWord: String { String(localized: "mobile.workspaces.done", defaultValue: "Done", bundle: .module) }
}
#endif
