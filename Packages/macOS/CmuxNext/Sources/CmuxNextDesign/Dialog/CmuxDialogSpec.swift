public import CmuxNextDesignTokens
import Foundation

nonisolated extension CmuxDialogSpec.Layout {
    private nonisolated struct ButtonsRequest: Encodable {
        let buttons: [DialogWireButton]
    }

    /// ``safeDefault`` when one of `buttons` is destructive, else ``standard`` (`dialog.layoutFor`): the end choices of a
    /// dialog then sit as quiet red text under Cancel and the default (Quit cmux?, Leo 2026-11-03).
    public init(alertFor buttons: [CmuxDialogButton]) {
        let wire = DesignCore.value("dialog.layoutFor", ButtonsRequest(buttons: buttons.map(DialogWireButton.init)), else: "standard")
        self = Self(rawValue: wire) ?? .standard
    }
}

nonisolated extension CmuxDialogSpec {
    /// The button Return presses (`dialog.keyButtons`): the first `.default`, else none. A person-only button is never
    /// pressed by a key.
    public var defaultButton: CmuxDialogButton? { button(keyButtons.defaultButton) }
    /// The button Escape presses (`dialog.keyButtons`): the first `.cancel`, else the only button (never a person-only one).
    public var cancelButton: CmuxDialogButton? { button(keyButtons.cancelButton) }

    private var keyButtons: KeyButtons {
        DesignCore.value("dialog.keyButtons", SpecRequest(spec: DialogWireSpec(self)), else: KeyButtons(defaultButton: nil, cancelButton: nil))
    }

    private func button(_ id: String?) -> CmuxDialogButton? {
        id.flatMap { id in buttons.first { $0.id == id } }
    }

    private nonisolated struct SpecRequest: Encodable {
        let spec: DialogWireSpec
    }

    private nonisolated struct KeyButtons: Decodable {
        let defaultButton: String?
        let cancelButton: String?
    }
}
