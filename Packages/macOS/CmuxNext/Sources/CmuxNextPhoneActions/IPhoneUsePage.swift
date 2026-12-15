public import CmuxNextPhone
public import CmuxNextSettings

/// Settings › iPhone Use's lists (`iphone_use` in the page's host lists): the Bluetooth status line (the connected
/// iPhone and its one next step, or Ready), and every saved answer, Always Allow or Never, with the phone's name when
/// this Mac sees it. Each row's Forget runs `phone.approval.forget`.
@MainActor
public struct IPhoneUsePage {
    public init() {}
    public struct Row: Sendable, Hashable {
        public let phoneID: String
        public let name: String
        public let decision: String
    }

    public static func rows(_ phones: PhoneService) -> [Row] {
        let saved = phones.iPhoneUse.saved
        func name(_ id: String) -> String { phones.devices.first { $0.id.description == id }?.name ?? id }
        return saved.always.map { Row(phoneID: $0, name: name($0), decision: "always") }
            + saved.never.map { Row(phoneID: $0, name: name($0), decision: "never") }
    }

    /// The page's `iphone_use` value: `{approvals: [{phone_id, name, decision}], status}`, where `status` is the
    /// Bluetooth status line (``statusJSON(_:)``). Reading it asks for a fresh status (at most every few seconds).
    public static func hostList(_ phones: PhoneService) -> JSONValue {
        phones.refreshBluetoothStatus()
        return ["approvals": .array(rows(phones).map { ["phone_id": .string($0.phoneID), "name": .string($0.name), "decision": .string($0.decision)] }),
                "status": statusJSON(phones.bluetoothStatus)]
    }

    /// `{phone_name, line, ready, allow_bluetooth, busy, steps: [{id, state, title, detail}]}`, or null before the first read.
    /// `busy`: cmux is reading Allow Bluetooth's answer (the row shows progress).
    /// `state` is done, current, todo or unknown (AssistiveTouch, which cmux can't read).
    public static func statusJSON(_ status: IPhoneBluetoothStatus?) -> JSONValue {
        guard let status else { return .null }
        let steps = status.steps.map { row -> JSONValue in
            ["id": .string(row.step.rawValue), "state": .string(row.state.rawValue), "title": .string(row.title),
             "detail": .string(row.detail)]
        }
        return ["phone_name": status.phoneName.map(JSONValue.string) ?? .null, "line": .string(status.line),
                "ready": .bool(status.isReady), "allow_bluetooth": .bool(status.offersAllowBluetooth), "busy": .bool(status.isBusy),
                "steps": .array(steps)]
    }
}
