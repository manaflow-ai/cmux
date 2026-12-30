import Foundation

/// Main-actor modal dialog and toast presentation hooks injected by the App so feature modules
/// can present native dialogs and toasts without depending on `CmuxNextDesign`.
public nonisolated struct ModalPresentationHost: Sendable {
    public var cancelTitle: String
    public var presentDialog: @MainActor @Sendable (CmuxDialogSpec, AnyObject?, @escaping @MainActor (CmuxDialogAnswer) -> Void) -> Void
    public var presentDialogAsync: @MainActor @Sendable (CmuxDialogSpec, AnyObject?) async -> CmuxDialogAnswer
    public var showToast: @MainActor @Sendable (CmuxToast, AnyObject) -> Void

    public init(
        cancelTitle: String = "Cancel",
        presentDialog: @escaping @MainActor @Sendable (CmuxDialogSpec, AnyObject?, @escaping @MainActor (CmuxDialogAnswer) -> Void) -> Void,
        presentDialogAsync: @escaping @MainActor @Sendable (CmuxDialogSpec, AnyObject?) async -> CmuxDialogAnswer,
        showToast: @escaping @MainActor @Sendable (CmuxToast, AnyObject) -> Void
    ) {
        self.cancelTitle = cancelTitle
        self.presentDialog = presentDialog
        self.presentDialogAsync = presentDialogAsync
        self.showToast = showToast
    }

    /// Test and fallback host: dismisses dialogs immediately and ignores toasts.
    public static let noop = ModalPresentationHost(
        cancelTitle: "Cancel",
        presentDialog: { _, _, completion in
            completion(CmuxDialogAnswer(button: "", role: .cancel, isDismissal: true))
        },
        presentDialogAsync: { _, _ in
            CmuxDialogAnswer(button: "", role: .cancel, isDismissal: true)
        },
        showToast: { _, _ in }
    )
}
