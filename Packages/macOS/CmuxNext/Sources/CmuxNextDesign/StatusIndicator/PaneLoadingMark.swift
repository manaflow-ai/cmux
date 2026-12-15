public import AppKit

/// The one loading mark a pane shows while it loads, restores or reconnects: the terminal, the
/// agent chat, a remote pane and a Mac screen pane all draw this, so two panes loading side by
/// side after a relaunch look the same (Leo, 2026-12-13: "there are different loading spinners
/// between terminal and agent gui, esp on restart to install").
///
/// It is the shared spinner glyph (``StatusIndicatorView/spinner()``: the configured style,
/// stroke, ink and clock) at one side and one opacity. Nothing else sizes or fades a pane's
/// loading mark. The agent page's own copy, drawn once the host's cover gave up
/// (webviews `paneMarkGeometry.ts`), reads ``defaultSide`` and ``defaultOpacity`` from this file.
@MainActor
public struct PaneLoadingMark {
    public init() {}
    /// The mark's side in points.
    public static let defaultSide: CGFloat = 16
    /// The mark's opacity over its ink: present, never louder than the pane under it.
    public static let defaultOpacity: CGFloat = 0.6

    /// The side every pane draws. A constant, not a tunable: the agent page's copy reads it from
    /// this file, so a live override would split the two marks again.
    public static var side: CGFloat { defaultSide }
    /// The opacity every pane draws.
    public static var opacity: CGFloat { defaultOpacity }

    /// A pane loading mark for Auto Layout: fixed at ``side``, faded to ``opacity``. Call ``StatusIndicatorView/spin(_:)`` to run it.
    public static func make() -> StatusIndicatorView {
        let mark = StatusIndicatorView.spinner()
        mark.translatesAutoresizingMaskIntoConstraints = false
        style(mark)
        NSLayoutConstraint.activate([
            mark.widthAnchor.constraint(equalToConstant: side),
            mark.heightAnchor.constraint(equalToConstant: side),
        ])
        return mark
    }

    /// Fades an existing spinner to the pane mark's opacity (a view that lays its mark out by frame
    /// sizes it at ``side`` itself).
    public static func style(_ mark: StatusIndicatorView) {
        mark.alphaValue = opacity
    }
}
