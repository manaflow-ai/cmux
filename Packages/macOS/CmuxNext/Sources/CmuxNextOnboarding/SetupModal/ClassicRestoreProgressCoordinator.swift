import Foundation

/// Keeps Classic restore progress in Lucas's welcome and hands it to a dismissible
/// native continuation panel when the welcome closes.
@MainActor
public final class ClassicRestoreProgressCoordinator {
    private let modal: () -> SetupModalController?
    private let showPanel: (ClassicImportProgress) -> Void
    private let updatePanel: (ClassicImportProgress) -> Void
    private let dismissPanel: () -> Void
    private var progress: ClassicImportProgress?
    private var inFlight = false

    public init(
        modal: @escaping () -> SetupModalController?,
        showPanel: @escaping (ClassicImportProgress) -> Void,
        updatePanel: @escaping (ClassicImportProgress) -> Void,
        dismissPanel: @escaping () -> Void
    ) {
        self.modal = modal
        self.showPanel = showPanel
        self.updatePanel = updatePanel
        self.dismissPanel = dismissPanel
    }

    public func publish(_ update: ClassicImportProgress) {
        inFlight = update.fraction < 1
        progress = update
        if let modal = modal(), modal.isPresented, modal.state.upgradingClassic {
            modal.state.classicRestoreProgress = update
            dismissPanel()
        } else if inFlight {
            showPanel(update)
            updatePanel(update)
        }
    }

    public func finish() {
        inFlight = false
        progress = nil
        modal()?.state.classicRestoreProgress = nil
        dismissPanel()
    }

    public func modalDidClose() {
        guard inFlight, let progress else { return }
        showPanel(progress)
        updatePanel(progress)
    }
}
