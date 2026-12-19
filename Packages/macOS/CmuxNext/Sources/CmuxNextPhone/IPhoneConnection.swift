public import Foundation

/// Setting `iphoneUse.connection`: how cmux reaches a real iPhone. One value for the Mac; Automatic decides per phone
/// from that phone's Cable checks. The raw values are `cmux-phone-core`'s (`connection::Preference`).
public enum IPhoneConnectionPreference: String, Sendable, Hashable, CaseIterable {
    case automatic, cable, bluetooth

    public static let `default`: IPhoneConnectionPreference = .automatic
}

/// The way a phone is reached: Cable (live screen, touches, buttons and keys over the USB cable through Xcode's
/// CoreDevice, no AssistiveTouch) or Bluetooth (this Mac as a Bluetooth keyboard and pointer).
public enum IPhoneConnectionKind: String, Sendable, Hashable, Codable, CaseIterable {
    case cable, bluetooth

    /// The raw value of the Cable driver's ``IPhoneDriverKind`` once it joins the registry. The app counts Cable as
    /// usable only when a registered driver has it, so Automatic stays on Bluetooth until then.
    public static let cableDriverName = "cable"

    /// Whether the Cable driver answered ready for one phone, from that phone's last driver readiness by driver name.
    /// A Cable driver that is missing, needs setup (its tunnel down, say) or is unavailable leaves Automatic on Bluetooth.
    public static func cableDriverReady(_ readiness: [String: IPhoneDriverReadiness]) -> Bool {
        readiness[cableDriverName] == .ready
    }
}

/// Cable's setup steps, in the order the person does them (`connection::CableStep`).
public enum IPhoneCableStep: String, Sendable, Hashable, Codable, CaseIterable {
    case xcode, trust, developerMode, developerTools
}

/// What the tools said about each Cable step for one phone (`connection::CableFacts`): true done, false not done,
/// nil unread.
public struct IPhoneCableFacts: Sendable, Hashable, Codable {
    public var xcode: Bool?
    public var trusted: Bool?
    public var developerMode: Bool?
    public var developerTools: Bool?
    public var missingFeatures: [String]

    public init(xcode: Bool? = nil, trusted: Bool? = nil, developerMode: Bool? = nil, developerTools: Bool? = nil,
                missingFeatures: [String] = []) {
        self.xcode = xcode
        self.trusted = trusted
        self.developerMode = developerMode
        self.developerTools = developerTools
        self.missingFeatures = missingFeatures
    }

    enum CodingKeys: String, CodingKey {
        case xcode, trusted
        case developerMode = "developer_mode"
        case developerTools = "developer_tools"
        case missingFeatures = "missing_features"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        xcode = try c.decodeIfPresent(Bool.self, forKey: .xcode)
        trusted = try c.decodeIfPresent(Bool.self, forKey: .trusted)
        developerMode = try c.decodeIfPresent(Bool.self, forKey: .developerMode)
        developerTools = try c.decodeIfPresent(Bool.self, forKey: .developerTools)
        missingFeatures = try c.decodeIfPresent([String].self, forKey: .missingFeatures) ?? []
    }
}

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

/// The rules of the connection: `cmux-phone-core`'s (`iphone_cable_facts`, `iphone_connection`). Swift runs the
/// tools and passes their output. A linked rules library from before them (the app FFI pin lags the Rust) answers
/// nothing: the facts and the status are then nil and the page shows Bluetooth's steps alone.
public struct IPhoneConnectionRules {
    public init() {}
    /// The tools' raw answers for one phone (`connection::CableReadings`).
    public struct Readings: Sendable, Hashable {
        public var coreDeviceFramework = false
        public var devicectlVersion: String?
        public var trusted: Bool?
        public var lockdownDeveloperMode: Bool?
        public var details: String?
        public var ddiServices: String?
        public var list: String?
        public var udid: String?

        public init() {}

        var fields: [String: Any] {
            var fields: [String: Any] = ["core_device_framework": coreDeviceFramework]
            let optional: [(String, Any?)] = [
                ("devicectl_version", devicectlVersion), ("trusted", trusted), ("lockdown_developer_mode", lockdownDeveloperMode),
                ("details", details), ("ddi_services", ddiServices), ("list", list), ("udid", udid),
            ]
            for (key, value) in optional { if let value { fields[key] = value } }
            return fields
        }
    }

    public static func facts(_ readings: Readings) -> IPhoneCableFacts? {
        try? PhoneRules.decode(IPhoneCableFacts.self, "facts", "iphone_cable_facts", readings.fields, what: "the Cable checks")
    }

    /// The connection for a phone with `facts` under `preference`; `cableDriver`: whether the Cable driver is registered and answered ready for this phone.
    public static func status(_ facts: IPhoneCableFacts, preference: IPhoneConnectionPreference, cableDriver: Bool) -> IPhoneConnectionStatus? {
        struct Reply: Decodable {
            struct Step: Decodable { let id: IPhoneCableStep; let state: IPhoneConnectionStatus.StepState }
            struct Choice: Decodable {
                let connection: IPhoneConnectionKind
                let preference: String
                let reason: IPhoneConnectionStatus.Reason
                let step: IPhoneCableStep?
                let cableReady: Bool
                enum CodingKeys: String, CodingKey { case connection, preference, reason, step, cableReady = "cable_ready" }
            }
            let steps: [Step]
            let choice: Choice
            let message: String
        }
        let fields: [String: Any] = ["preference": preference.rawValue, "facts": PhoneRules.field(facts), "cable_driver": cableDriver]
        guard let reply = try? PhoneRules.reply(Reply.self, "iphone_connection", fields, what: "the connection") else { return nil }
        return IPhoneConnectionStatus(
            connection: reply.choice.connection, preference: IPhoneConnectionPreference(rawValue: reply.choice.preference) ?? preference,
            reason: reply.choice.reason, step: reply.choice.step, cableReady: reply.choice.cableReady,
            steps: reply.steps.map { IPhoneConnectionStatus.StepRow(step: $0.id, state: $0.state) }, message: reply.message)
    }
}
