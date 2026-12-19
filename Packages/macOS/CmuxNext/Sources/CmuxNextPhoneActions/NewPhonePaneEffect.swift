public import CmuxNextActions
public import CmuxNextPhone

/// New Phone Pane (palette, View menu, `cmux pane new-phone`, the `app_pane_new_phone` MCP tool; once New Simulator
/// Pane, which sent an agent driving a real iPhone elsewhere, 2026-12-18): which phone the new pane right of the
/// caller's shows. `device` (`dev:<udid>`, `sim:<udid>` or a name) picks it, and a tab already showing it in the
/// window is used instead of a second pane; without it, a simulator no open tab shows yet (else the default phone).
/// An agent's pane on a real iPhone asks iPhone Use first, as `phone.show` does (``PhoneAgentGate/authorizePane``).
@MainActor
public struct NewPhonePaneEffect {
    public init() {}

    /// The action's effect. `open` opens a phone tab on a phone (nil: the tab's default) in a new pane and answers its
    /// refusal; `selectShown` uses a tab in the window that shows the phone already, true when one does.
    public static func effect(_ invocation: ActionInvocation, phones: PhoneService, shown: [PhoneDeviceID],
                              open: @escaping @MainActor (PhoneDeviceID?) -> String?,
                              selectShown: @escaping @MainActor (PhoneDeviceID) -> Bool) -> ActionEffect {
        let named = invocation["device"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        let picked = named == nil ? phones.paneDevice(besides: shown) : nil
        // The person's pane, or an agent's on a simulator, opens in this turn as it always did.
        if named == nil, picked?.mode != .device || PhoneAgentGate.agent(invocation) == nil {
            return open(picked).map { .refused($0) } ?? .done
        }
        // action-wait-allow: a named phone is looked up in the phone list (simctl, devicectl), and an agent's pane on a real iPhone waits for the person's iPhone Use answer
        return .waiting(.externalProcess) {
            do {
                let device = if let picked { try await phones.device(picked) } else { try await PhoneActionArgs.device(invocation, phones) }
                try await PhoneAgentGate.authorizePane(device, invocation, phones)
                if selectShown(device.id) { return nil }
                return open(device.id).map { ActionWorkFailure(stringLiteral: $0) }
            } catch {
                return PhoneActionBinding.failure(error)
            }
        }
    }
}
