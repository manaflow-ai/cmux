public import CmuxNextMobile

/// Passkey requests of this Mac's browser tabs answered on an approved iPhone (`passkey-approval`,
/// cmux-next-ios/PROTOCOL.md). DEBUG builds only (`MobileHostPasskeyAsks.available`).
@MainActor
public struct IPhonePasskeyApproval {
    private let host: IPhoneHostService

    public init(host: IPhoneHostService) { self.host = host }

    /// An approved iPhone has cmux open and would show a passkey request now; observed.
    public var phoneListens: Bool { !host.state.passkeyPhones.isEmpty }

    /// Shows `ask` on the iPhone; cancelling the task closes its sheet.
    public func answer(_ ask: MobileHostPasskeyAsk) async -> MobileHostPasskeyOutcome {
        guard phoneListens else { return .failed(reason: "no_phone") }
        return await host.supervisor.askPasskey(ask)
    }
}
