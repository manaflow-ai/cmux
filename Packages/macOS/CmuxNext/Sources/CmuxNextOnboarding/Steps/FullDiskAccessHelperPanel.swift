import AppKit
import CmuxNextDesign

/// Import's Open Settings for Safari, with the helper holding Full Disk Access
/// (``CmuxNextBrowserImport/ProtectedFileReader``): the drag panel docked to System Settings'
/// Full Disk Access list shows the helper to drag in, and says that turning it on restarts only
/// that small helper, never cmux. One at a time (one System Settings window). It goes when the
/// person goes back, when System Settings closes, or when Safari reads (``ImportStepModel``'s
/// next detection). The import step owns one.
@MainActor
final class FullDiskAccessHelperPanel {
    private var panel: HelperDragPanel?

    /// Docks the panel for `helper`; a panel already up is replaced.
    func show(helper: URL) {
        hide()
        // Never in an agent's no-activate launch: the panel floats over the person's own work (cmux#65901).
        guard ComputerUseHelperPanels.showsPanel(noActivate: WindowPlacement.noActivate) else { return }
        // Full Disk Access is one list, docked like Accessibility's.
        let next = HelperDragPanel(appURL: helper, pane: .accessibility, grant: OnboardingStrings.fullDiskAccessGrant,
                                   footnote: OnboardingStrings.fullDiskAccessHelperRestarts,
                                   onBack: { [weak self] in self?.back() }, onDrop: {}, onLost: { [weak self] in self?.hide() })
        next.show(on: NSScreen.main)
        panel = next
    }

    var isShown: Bool { panel != nil }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }

    /// The back button: the panel goes and cmux comes forward (onboarding looks for Safari's data again).
    private func back() {
        hide()
        guard !WindowPlacement.noActivate else { return }
        FocusRoute(.person, "full disk access panel back").activateApp()
    }
}
