public import CmuxNextActions
public import CmuxNextPhone

/// `phone.status`'s `connection` (and so `ip_status`'s): which way cmux reaches the phone, the person's setting, why,
/// one English sentence for the agent, and Cable's checklist.
@MainActor
public struct IPhoneConnectionAnswers {
    public init() {}

    /// `device`'s connection with its Cable checks read now; lockdown's trust and Developer Mode answers come from the
    /// status reader's lanes when the app set one.
    public static func connection(_ device: PhoneDevice, _ phones: PhoneService) async -> IPhoneConnectionStatus? {
        var cable: (trusted: Bool, developerMode: Bool?)?
        if let work = phones.statusReader?.work { cable = await IPhoneBluetoothStatus.cable(device.id.raw, on: work) }
        return await phones.connectionStatus(for: device, trusted: cable?.trusted, developerMode: cable?.developerMode)
    }

    /// `{active, preference, reason, step?, cable_ready, message, cable_steps: [{step, state}]}`.
    public static func fields(_ connection: IPhoneConnectionStatus) -> [String: ActionResultValue] {
        var fields: [String: ActionResultValue] = [
            "active": .string(connection.connection.rawValue), "preference": .string(connection.preference.rawValue),
            "reason": .string(connection.reason.rawValue), "cable_ready": .bool(connection.cableReady),
            "message": .string(connection.message),
            "cable_steps": .array(connection.steps.map { .object(["step": .string($0.step.rawValue), "state": .string($0.state.rawValue)]) }),
        ]
        if let step = connection.step { fields["step"] = .string(step.rawValue) }
        return fields
    }
}
