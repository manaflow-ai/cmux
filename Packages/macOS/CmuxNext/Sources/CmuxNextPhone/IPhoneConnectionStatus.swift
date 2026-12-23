/// The connection one phone uses, why, and Cable's checklist (the `iphone_connection` op's answer).
public struct IPhoneConnectionStatus: Sendable, Hashable {
    /// Why the phone uses its connection (`connection::Reason`).
    public enum Reason: String, Sendable, Hashable, Codable {
        case chosen
        case cableReady = "cable_ready"
        case cableStep = "cable_step"
        case cableChecking = "cable_checking"
        case cableNotAvailable = "cable_not_available"
    }

    public enum StepState: String, Sendable, Hashable, Codable {
        case done, current, unknown, todo
    }

    public struct StepRow: Sendable, Hashable {
        public let step: IPhoneCableStep
        public let state: StepState
        public var title: String { IPhoneConnectionStrings.title(step) }
        public var detail: String { IPhoneConnectionStrings.detail(step) }
    }

    public let connection: IPhoneConnectionKind
    public let preference: IPhoneConnectionPreference
    public let reason: Reason
    /// The Cable step that decided it (not done, or unread); nil when Cable is ready or was not considered.
    public let step: IPhoneCableStep?
    /// Whether every Cable step is done.
    public let cableReady: Bool
    /// Cable's checklist, in order.
    public let steps: [StepRow]
    /// One English sentence for agents (`phone.status`'s `connection.message`).
    public let message: String

    public init(connection: IPhoneConnectionKind, preference: IPhoneConnectionPreference, reason: Reason, step: IPhoneCableStep?,
                cableReady: Bool, steps: [StepRow], message: String) {
        self.connection = connection
        self.preference = preference
        self.reason = reason
        self.step = step
        self.cableReady = cableReady
        self.steps = steps
        self.message = message
    }

    /// The one line for the person (localized): which connection is used and why.
    public var line: String { IPhoneConnectionStrings.reason(self) }
}
