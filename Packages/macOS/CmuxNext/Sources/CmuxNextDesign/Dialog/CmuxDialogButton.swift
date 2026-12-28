public import CmuxNextDesignTokens

nonisolated extension CmuxDialogButton {
    public static func ok(_ title: String = CmuxDialogStrings.ok) -> CmuxDialogButton {
        CmuxDialogButton(id: "ok", title: title, role: .default)
    }

    public static func cancel(_ title: String = CmuxDialogStrings.cancel) -> CmuxDialogButton {
        CmuxDialogButton(id: "cancel", title: title, role: .cancel)
    }
}
