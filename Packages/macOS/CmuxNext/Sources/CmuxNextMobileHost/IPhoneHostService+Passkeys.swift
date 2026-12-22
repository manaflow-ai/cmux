public import CmuxNextMobile

/// Passkey requests of this Mac's browser tabs answered on an approved iPhone (`passkey-approval`,
/// cmux-next-ios/PROTOCOL.md). DEBUG builds only: the iPhone signs with test keys until Apple gives its
/// app the browser passkey entitlement. A release build never turns hostd's switch on.
extension IPhoneHostService {
    #if DEBUG
    static let passkeyApprovalAvailable = true
    #else
    static let passkeyApprovalAvailable = false
    #endif

    /// An approved iPhone has cmux open and would show a passkey request now; observed.
    public var passkeyPhoneListens: Bool { Self.passkeyApprovalAvailable && !state.passkeyPhones.isEmpty }

    /// Shows `ask` on the iPhone; cancelling the task closes its sheet.
    public func answerPasskey(_ ask: MobileHostPasskeyAsk) async -> MobileHostPasskeyOutcome {
        guard passkeyPhoneListens else { return .failed(reason: "no_phone") }
        return await supervisor.askPasskey(ask)
    }
}
