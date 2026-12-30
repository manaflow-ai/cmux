import AppKit
public import CmuxNextDesignTokens

extension ModalPresentationHost {
    /// Production modal host backed by `CmuxDialogCenter.shared` and `CmuxToastCenter.shared`.
    public static let design = ModalPresentationHost(
        cancelTitle: CmuxDialogStrings.cancel,
        presentDialog: { spec, window, completion in
            let scope: CmuxDialogScope = (window as? NSWindow).map { .window($0) } ?? .app
            CmuxDialogCenter.shared.present(spec, in: scope, completion: completion)
        },
        presentDialogAsync: { spec, window in
            let scope: CmuxDialogScope = (window as? NSWindow).map { .window($0) } ?? .app
            return await CmuxDialogCenter.shared.present(spec, in: scope)
        },
        showToast: { toast, window in
            guard let nsWindow = window as? NSWindow else { return }
            _ = CmuxToastCenter.shared.show(toast, in: nsWindow)
        }
    )
}
