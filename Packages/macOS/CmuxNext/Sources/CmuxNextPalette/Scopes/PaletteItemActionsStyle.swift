public import CmuxNextDesign

/// What Tab on a row with commands does (`palette.itemActions`).
public nonisolated enum PaletteItemActionsStyle: String, Sendable, CaseIterable, TunableChoice {
    /// Nothing: the floating Actions menu is Cmd-K's and the foot's, never Tab's.
    case menu
    /// The row's commands as a scope with a chip; Backspace returns.
    case scope

    public var tunableTitle: String {
        switch self {
        case .menu: "Nothing (Cmd-K opens the menu)"
        case .scope: "Scope (chip, Backspace returns)"
        }
    }
}
