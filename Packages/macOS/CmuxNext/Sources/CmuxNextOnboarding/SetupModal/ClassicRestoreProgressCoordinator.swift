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
        let final = progress.map {
            ClassicImportProgress(fraction: 1, handled: $0.total, total: $0.total)
        }
        inFlight = false
        progress = nil
        if let modal = modal(), modal.isPresented, modal.state.upgradingClassic, let final, final.total > 0 {
            modal.state.classicRestoreProgress = final
        } else {
            modal()?.state.classicRestoreProgress = nil
        }
        dismissPanel()
    }

    public func modalDidClose() {
        guard inFlight, let progress else { return }
        showPanel(progress)
        updatePanel(progress)
    }
}
