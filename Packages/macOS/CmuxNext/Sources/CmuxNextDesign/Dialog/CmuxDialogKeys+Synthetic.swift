// Keys an automation socket names (`debug.dialog {key}`, `debug.key`), and the dialogs its synthetic input never answers.
extension CmuxDialogKeys {
    /// A key by `debug.dialog`'s name: `return`, `escape`, `tab`, `shift-tab`, `cmd-<c>`.
    public static func named(_ name: String) -> (Key, Modifiers)? {
        switch name {
        case "return": return (.return, [])
        case "escape": return (.escape, [])
        case "tab": return (.tab, [])
        case "shift-tab": return (.tab, .shift)
        default:
            guard name.hasPrefix("cmd-"), name.count == 5, let character = name.last else { return nil }
            return (.character(character), .command)
        }
    }

    /// Synthetic input (`debug.key`, `debug.view_key`, `debug.mouse`) while a dialog in `userOnly` shows: refused, since a
    /// Return reaches the blocking dialog's keyboard (`KeyRouter.answersBlockingDialog`) and a click lands on its buttons,
    /// so an agent would answer it as the person (review follow-up on #43392, F1; `dialog.syntheticInputRefusal`). Input that `onlyCancels` (a bare
    /// Escape, a read) stays, as `debug.dialog {dismiss}` does. `showing` names dialogs up now that the center does not hold (a
    /// card in the window's overlay). The refusal's message, or nil when the input may run.
    public static func syntheticInputRefusal(_ records: [CmuxDialogCenter.Record], showing: [String] = [], userOnly: Set<String>, onlyCancels: Bool) -> String? {
        let request = RefusalRequest(records: records.map { RefusalRecord(visible: $0.visible, identifier: $0.spec.identifier) } + showing.map { RefusalRecord(visible: true, identifier: $0) },
                                     userOnly: userOnly.sorted(), onlyCancels: onlyCancels)
        return DesignCore.value("dialog.syntheticInputRefusal", request, else: String?.none)
    }

    /// A `debug.key` request that only cancels or reads: a bare Escape with no `modifiers` and no `sequence`, or `read`
    /// (`last`, `dry_run`; `dialog.onlyCancels`).
    public static func onlyCancels(key: String?, modifiers: Int, sequence: Bool, read: Bool) -> Bool {
        DesignCore.value("dialog.onlyCancels", OnlyCancelsRequest(key: key, modifiers: modifiers, sequence: sequence, read: read), else: read)
    }

    private nonisolated struct RefusalRecord: Encodable {
        let visible: Bool
        let identifier: String?
    }

    private nonisolated struct RefusalRequest: Encodable {
        let records: [RefusalRecord]
        let userOnly: [String]
        let onlyCancels: Bool
    }

    private nonisolated struct OnlyCancelsRequest: Encodable {
        let key: String?
        let modifiers: Int
        let sequence: Bool
        let read: Bool
    }
}
