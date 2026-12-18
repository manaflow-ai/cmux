#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The line under the open tab's title in the page's strip (`WorkspaceSubtitle`, through
/// `tabsKitStripSubtitle`), live: it reads the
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
        WorkspaceSubtitleLine(facts: facts, style: WorkspaceSubtitle.Style(switchValue: styleValue), title: workspace?.title,
                              font: nil)
            .onChange(of: mac?.isOnline ?? true, initial: true) { _, online in macOffline.update(down: !online) }
    }
}

/// One subtitle (`WorkspaceSubtitle`) as the bar draws it, from plain facts: the widest of its lines
/// that fits. Its own view so galleries draw every state without a workspace.
public struct WorkspaceSubtitleLine: View {
    let facts: WorkspaceSubtitle.Facts
    let style: WorkspaceSubtitle.Style
    /// The workspace's name, leading the line (`WorkspaceSubtitle.lines(_:style:title:)`); nil: the facts alone.
    let title: String?
    /// Nil: the font the line is drawn in already (the strip's chip sets its own small size).
    let font: Font?

    public init(facts: WorkspaceSubtitle.Facts, style: WorkspaceSubtitle.Style, title: String? = nil, font: Font? = .footnote) {
        self.facts = facts
        self.style = style
        self.title = title
        self.font = font
    }

    public var body: some View {
        let lines = WorkspaceSubtitle.lines(facts, style: style, title: title)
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
        .transformEnvironment(\.font) { if let font { $0 = font } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WorkspaceSubtitle.accessibilityText(facts, style: style, title: title))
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
            case .title:
                // The workspace's name, in the label's color: the line's anchor, the facts after it quieter.
                run.foregroundColor = theme.colors.label.color
                run.inlinePresentationIntent = .stronglyEmphasized
            }
            string += run
        }
        return Text(string)
    }
}
#endif
