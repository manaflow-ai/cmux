public import CmuxNextDesignTokens

nonisolated extension CmuxDialogAnswer {
    /// The answer when a dialog ends without a press (its tab closed, the
    /// app quits): the cancel button, else a synthetic "cancel".
    static func dismissed(_ spec: CmuxDialogSpec, values: [String: CmuxDialogValue]) -> CmuxDialogAnswer {
        let cancel = spec.cancelButton
        return CmuxDialogAnswer(button: cancel?.id ?? "cancel", role: cancel?.role ?? .cancel, values: values, isDismissal: true)
    }
}
