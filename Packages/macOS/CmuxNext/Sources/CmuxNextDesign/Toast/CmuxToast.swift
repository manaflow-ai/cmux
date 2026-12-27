public import CmuxNextDesignTokens

nonisolated extension CmuxToast.Action {
    public static func undo(_ title: String = CmuxToastStrings.undo) -> CmuxToast.Action { CmuxToast.Action(title: title, isUndo: true) }
    public static func reopen(_ title: String = CmuxToastStrings.reopen) -> CmuxToast.Action { CmuxToast.Action(title: title) }
}
