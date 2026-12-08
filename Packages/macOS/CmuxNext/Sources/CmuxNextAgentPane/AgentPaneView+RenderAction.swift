import AppKit
import CmuxNextDesign
import CmuxNextPages
import CmuxNextWakeups
import Foundation

/// Hosts a single `CmuxFloatingDialogPanel` confirmation prompt for a generative UI action,
/// verifying `Run` / `Open` strictly through `CmuxDialogPersonClick` in `NSWindow.sendEvent`
/// (matching `AddServerDialog` / `PairInviteDialog` / `JoinConsentAskPanel`).
@MainActor
private final class RenderActionConfirmationPresenter {
    private let panel: CmuxFloatingDialogPanel
    private var continuation: CheckedContinuation<Bool, Never>?
    private var finished = false

    init(spec: CmuxDialogSpec, confirmID: String, anchor: @escaping @MainActor () -> NSWindow?,
         sources: EventSourceProcesses, activationDelay: TimeInterval) {
        let panel = CmuxFloatingDialogPanel(identifier: spec.identifier ?? AgentPaneView.renderActionRunCommandIdentifier)
        panel.anchor = anchor
        panel.takesKeyboardOnShow = false
        panel.hidesWhenInactive = false
        let click = CmuxDialogPersonClick(activationDelay: activationDelay)
        let check = PersonInputCheck(sources: sources)
        click.isPersonEvent = { check.isPerson($0) }
        panel.personOnlyClick = click
        self.panel = panel
        panel.onPersonPress = { [weak self] id in
            guard id == confirmID else { return }
            self?.finish(true)
        }
        panel.onHide = { [weak self] in
            self?.finish(false)
        }
        panel.show(spec) { [weak self] id in
            // SECURITY: ignore `confirmID` from button actions (Return/Space/AXPress/performClick);
            // only `panel.onPersonPress` (verified HID leftMouseDown -> leftMouseUp after
            // `activationDelay` inside `CmuxFloatingDialogPanel.sendEvent`) can confirm.
            if id != confirmID { self?.finish(false) }
        }
        click.shown()
    }

    func awaitConfirmation() async -> Bool {
        if finished { return false }
        return await withCheckedContinuation { continuation in
            if finished {
                continuation.resume(returning: false)
            } else {
                self.continuation = continuation
            }
        }
    }

    func dismiss() {
        finish(false)
    }

    private func finish(_ approved: Bool) {
        guard !finished else { return }
        finished = true
        panel.onHide = nil
        panel.onPersonPress = nil
        panel.hide()
        let cont = continuation
        continuation = nil
        cont?.resume(returning: approved)
    }
}

extension AgentPaneView {
    /// Dialog identifiers for generative UI confirmation panels, also registered in
    /// `DebugDialog.userOnly` for defense in depth.
    public static let renderActionRunCommandIdentifier = "agentPane.renderAction.runCommand"
    public static let renderActionOpenUrlIdentifier = "agentPane.renderAction.openUrl"
    public static let renderActionIdentifiers: Set<String> = [
        renderActionRunCommandIdentifier, renderActionOpenUrlIdentifier,
    ]

    /// Minimum dwell time after the confirmation panel is shown before a hardware mouse-down on
    /// `Run` / `Open` is accepted, defeating double-click clickjacking (matching Chrome's
    /// `InputEventActivationProtector` / `CmuxDialogPersonClick`).
    static let renderActionActivationDelay: TimeInterval = 0.5

    /// Native AppKit confirmation panels for actions requested from an isolated generative UI
    /// frame (`AgentPaneRenderAction`). Presented in a `CmuxFloatingDialogPanel` anchored over the
    /// pane's window with `CmuxDialogPersonClick(activationDelay: 0.5)` and `PersonInputCheck` in
    /// `NSWindow.sendEvent` so genuine clicks work cleanly across both WebKit and Chromium without
    /// `WindowOverlayHost` relocation or `.nonactivatingPanel` mouseUp drops, while untrusted
    /// iframes, Return/Space keys, AXPress, double-click races, `debug.dialog`, and synthetic/posted
    /// clicks can never approve the sheet.
    func installRenderActions() {
        model.modalHost.isShownForModal = { [weak self] in
            self?.isShownToPerson ?? false
        }
        model.modalHost.onConfirmRenderAction = { [weak self] confirmation in
            guard let self, self.isShownToPerson, self.window != nil else { return false }
            let spec = Self.renderActionDialogSpec(confirmation)
            let confirmID: String = switch confirmation {
            case .runCommand: "run"
            case .openUrl: "open"
            }
            let presenter = RenderActionConfirmationPresenter(
                spec: spec, confirmID: confirmID,
                anchor: { [weak self] in self?.window },
                sources: self.eventSources,
                activationDelay: Self.renderActionActivationDelay
            )
            self.model.modalHost.onDismissRenderAction = { [weak presenter] in presenter?.dismiss() }
            defer { self.model.modalHost.onDismissRenderAction = nil }
            return await withTaskCancellationHandler {
                await presenter.awaitConfirmation()
            } onCancel: {
                MainDelivery().run { presenter.dismiss() }
            }
        }
        model.modalHost.onOpenRenderURL = { [weak self] url in
            self?.openURL(url, [])
        }
    }

    static func renderActionDialogSpec(_ confirmation: AgentPaneRenderActionConfirmation) -> CmuxDialogSpec {
        let show = AgentPaneHarnessEnablePrompt.visible
        switch confirmation {
        case .runCommand(let command, let cwd):
            // Place `Folder:` first (above any scroll fold), then scroll notice if total dialog
            // content exceeds `CmuxDialogMetrics` scroll thresholds, then command lines.
            let folderLine = "Folder: \(show(cwd))"
            let commandLines = AgentPaneRenderActionValidator.displayCommandLines(command).map(show)
            var lines = [folderLine]
            let totalLines = 1 + commandLines.count
            let totalChars = folderLine.count + commandLines.reduce(0) { $0 + $1.count }
            if (totalLines > AgentPaneRenderActionValidator.dialogScrollLineThreshold
                || totalChars > AgentPaneRenderActionValidator.dialogScrollCharThreshold),
               !commandLines.contains(where: { $0.contains("scroll to inspect") }) {
                lines.append("Long command — scroll to inspect all of it before clicking Run:")
            }
            lines.append(contentsOf: commandLines)
            return CmuxDialogSpec(
                title: "Run command from generated UI?",
                lines: lines,
                buttons: [.cancel(), CmuxDialogButton(id: "run", title: "Run", role: .destructive, personOnly: true)],
                identifier: renderActionRunCommandIdentifier
            )
        case .openUrl(_, let displayURL, let warning, _):
            // Place any security warning first (above any scroll fold) before long URLs.
            var lines: [String] = []
            if let warning { lines.append(warning) }
            let shownURL = show(displayURL)
            let totalChars = (warning?.count ?? 0) + shownURL.count
            if totalChars > AgentPaneRenderActionValidator.dialogScrollCharThreshold {
                lines.append("Long URL (\(displayURL.count) chars) — scroll to inspect all of it before clicking Open:")
            }
            lines.append(shownURL)
            return CmuxDialogSpec(
                title: "Open link from generated UI?",
                lines: lines,
                buttons: [.cancel(), CmuxDialogButton(id: "open", title: "Open", role: .default, personOnly: true)],
                identifier: renderActionOpenUrlIdentifier
            )
        }
    }
}
