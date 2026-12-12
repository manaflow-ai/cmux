#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// A workspace row's second line while an agent in it drives an iPhone, the Mac's screen or a
/// browser (`Workspace.agentDrives`): the drive's glyph and "Claude is using an iPhone", in place of
/// the working line, as the Mac's sidebar row shows its drive indicator over the presence dots.
/// A row that needs the person keeps its "Needs you" line: answering comes first.
struct AgentDriveLine: View {
    let drive: AgentDrive

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: drive.kind.systemImage)
                .imageScale(.small)
                .accessibilityHidden(true)
            ShimmerText(text: drive.line)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("workspace.agentDrive.\(drive.kind.rawValue)")
    }

    /// The drive a row with `status` shows, nil when it shows its usual line.
    static func shown(_ workspace: Workspace, status: WorkspaceStatus) -> AgentDrive? {
        switch status {
        case .working, .done, .idle: workspace.shownDrive
        case .needsYou, .creating, .offline: nil
        }
    }
}

extension WorkspacesList {
    /// The row menu's Stop for an agent driving from this workspace (an agent chat's turn: the
    /// phone's Stop, `session/cancel`). Nil when nothing the phone can stop drives here.
    func agentDriveMenu(_ ws: Workspace) -> UIMenu? {
        let stoppable = ws.agentDrives.filter(\.canStop)
        guard !stoppable.isEmpty else { return nil }
        let creator = creator
        let items: [UIMenuElement] = stoppable.map { drive in
            let item = UIAction(title: drive.stopTitle, image: UIImage(systemName: "stop.circle"), attributes: .destructive) { _ in
                Task { await creator.stopDrive(drive, in: ws) }
            }
            item.subtitle = drive.line
            return item
        }
        return UIMenu(options: .displayInline, children: items)
    }
}
#endif
