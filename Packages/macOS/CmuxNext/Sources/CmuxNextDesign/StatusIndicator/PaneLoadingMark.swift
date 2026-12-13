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
public enum PaneLoadingMark {
    /// The mark's side in points.
    public static let defaultSide: CGFloat = 16
    /// The mark's opacity over its ink: present, never louder than the pane under it.
    public static let defaultOpacity: CGFloat = 0.6

    /// The side every pane draws (``PaneLoadingMarkTunables/side``, ``defaultSide`` unless tuned).
    public static var side: CGFloat { CGFloat(PaneLoadingMarkTunables.side.value) }
    /// The opacity every pane draws (``PaneLoadingMarkTunables/opacity``, ``defaultOpacity`` unless tuned).
    public static var opacity: CGFloat { CGFloat(PaneLoadingMarkTunables.opacity.value) }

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

/// Debug Settings tunables for ``PaneLoadingMark`` (section "Status Indicators"), so its look can
/// be compared live on a DEV build without a rebuild.
public nonisolated enum PaneLoadingMarkTunables {
    public static let side = Tunable<Double>.number(
        "pane.loadingMark.side", .status, "Pane loading mark size",
        help: "Side of the loading mark every pane (terminal, agent chat, remote, Mac screen) shows while it loads.",
        default: 16, range: 10...32, step: 1, unit: .points, code: "PaneLoadingMark.defaultSide")
    public static let opacity = Tunable<Double>.number(
        "pane.loadingMark.opacity", .status, "Pane loading mark opacity",
        help: "Opacity of the loading mark every pane shows while it loads.",
        default: 0.6, range: 0.1...1, step: 0.05, unit: .fraction, code: "PaneLoadingMark.defaultOpacity")
}
