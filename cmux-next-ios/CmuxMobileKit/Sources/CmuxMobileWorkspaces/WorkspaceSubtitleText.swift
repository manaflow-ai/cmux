#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The line under an open workspace's title in the bar (`WorkspaceSubtitle`), live: it reads the
/// workspace and its Mac, so a tab opened, an agent that starts waiting or a
/// Mac that goes offline re-runs this line alone. It shows the widest of the subtitle's lines that
/// fits; the last one truncates at its end. VoiceOver reads the widest line whatever is shown.
struct WorkspaceSubtitleText: View {
    let source: WorkspaceTabsSource
    @AppStorage(DevSwitch.workspaceSubtitle.key) private var styleValue = DevSwitch.workspaceSubtitle.defaultValue
    /// The Mac's offline state says so only once it has lasted the shared quiet bound.
    @State private var macOffline = QuietStatusGate(delay: WorkspaceSubtitle.macOfflineDelay)

    var body: some View {
        let workspace = source.workspace
        let mac = workspace.flatMap { workspace in source.store.teams.lazy.flatMap(\.macs).first { $0.id == workspace.macID } }
        let facts = workspace.map { WorkspaceSubtitle.Facts(workspace: $0, mac: mac, macOfflineShown: macOffline.isShown) }
            ?? WorkspaceSubtitle.Facts(tabs: 0, macName: "")
        WorkspaceSubtitleLine(facts: facts, style: WorkspaceSubtitle.Style(switchValue: styleValue))
            .onChange(of: mac?.isOnline ?? true, initial: true) { _, online in macOffline.update(down: !online) }
    }
}

/// One subtitle (`WorkspaceSubtitle`) as the bar draws it, from plain facts: the widest of its lines
/// that fits. Its own view so galleries draw every state without a workspace.
public struct WorkspaceSubtitleLine: View {
    let facts: WorkspaceSubtitle.Facts
    let style: WorkspaceSubtitle.Style

    public init(facts: WorkspaceSubtitle.Facts, style: WorkspaceSubtitle.Style) {
        self.facts = facts
        self.style = style
    }

    public var body: some View {
        let lines = WorkspaceSubtitle.lines(facts, style: style)
        ViewThatFits(in: .horizontal) {
            // visible-only: one subtitle's lines, at most five, each short.
            ForEach(lines.indices, id: \.self) { index in
                Self.text(lines[index])
                    .lineLimit(1)
                    // Every line but the last offers its whole width, so a line that does not fit is
                    // passed over; the last takes the width it gets and truncates.
                    .fixedSize(horizontal: index < lines.count - 1, vertical: false)
            }
        }
        .font(.footnote)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WorkspaceSubtitle.accessibilityText(facts, style: style))
        .accessibilityIdentifier("workspace.subtitle")
    }

    /// The line's parts joined by the separator, each in its tone's color: what waits on the person in
    /// the Workspaces list's needs-you color, the rest secondary.
    static func text(_ line: WorkspaceSubtitle.Line) -> Text {
        var string = AttributedString()
        for (index, part) in line.parts.enumerated() {
            if index > 0 {
                var separator = AttributedString(WorkspaceSubtitle.separator)
                separator.foregroundColor = theme.colors.label2.color
                string += separator
            }
            var run = AttributedString(part.text)
            switch part.tone {
            case .attention:
                run.foregroundColor = theme.colors.needsYou.color
                run.inlinePresentationIntent = .stronglyEmphasized
            case .offline, .secondary:
                run.foregroundColor = theme.colors.label2.color
            }
            string += run
        }
        return Text(string)
    }
}
#endif
