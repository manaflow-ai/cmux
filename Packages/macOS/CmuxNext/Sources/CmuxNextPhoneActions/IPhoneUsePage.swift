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
                "status": statusJSON(phones.bluetoothStatus, connection: phones.connectionStatus, camera: phones.camera)]
    }

    /// `{phone_name, line, ready, allow_bluetooth, busy, steps: [{id, state, title, detail}], connection}`, or null before
    /// the first read. `busy`: cmux is reading Allow Bluetooth's answer (the row shows progress).
    /// `state` is done, current, todo or unknown (AssistiveTouch, which cmux can't read). `line` and `steps` are
    /// Bluetooth's; `connection` (``connectionJSON(_:bluetooth:)``) is absent before Cable's checks are read, `camera`
    /// (``cameraJSON(_:)``) when no Computer Use helper answered.
    public static func statusJSON(_ status: IPhoneBluetoothStatus?, connection: IPhoneConnectionStatus? = nil,
                                  camera: IPhoneCameraStatus? = nil) -> JSONValue {
        guard let status else { return .null }
        let steps = status.steps.map { row -> JSONValue in
            ["id": .string(row.step.rawValue), "state": .string(row.state.rawValue), "title": .string(row.title),
             "detail": .string(row.detail)]
        }
        return ["phone_name": status.phoneName.map(JSONValue.string) ?? .null, "line": .string(status.line),
                "ready": .bool(status.isReady), "allow_bluetooth": .bool(status.offersAllowBluetooth), "busy": .bool(status.isBusy),
                "steps": .array(steps), "connection": connection.map { connectionJSON($0, bluetooth: status) } ?? .null,
                "camera": camera.map(cameraJSON) ?? .null]
    }

    /// The live screen's Camera row: `{state, title, line, ready, busy, button, button_title}`. `state` is the
    /// helper's grant (granted, not_determined, denied, restricted, unavailable); `button` is `allow` (asks macOS once),
    /// `open_settings` (Privacy & Security › Camera) or null; both run `phone.allowCamera`, the person's own click.
    /// `busy`: macOS's dialog is open.
    public static func cameraJSON(_ camera: IPhoneCameraStatus) -> JSONValue {
        ["state": .string(camera.access.rawValue), "title": .string(camera.title), "line": .string(camera.line),
         "ready": .bool(camera.isReady), "busy": .bool(camera.asking), "button": camera.button.map { .string($0.rawValue) } ?? .null,
         "button_title": camera.buttonTitle.map(JSONValue.string) ?? .null]
    }

    /// Both connections with what each needs, which one the phone uses and why: `{preference, active, reason, line,
    /// options: [{id, title, needs, active, ready, steps?}]}`. `line` is the person's one line ("Using Bluetooth:
    /// Developer Mode is off."); Cable's option carries its checklist (`state` done, current, unknown or todo), Bluetooth's
    /// is the status's own `steps`.
    public static func connectionJSON(_ connection: IPhoneConnectionStatus, bluetooth: IPhoneBluetoothStatus) -> JSONValue {
        let cableSteps = connection.steps.map { row -> JSONValue in
            ["id": .string(row.step.rawValue), "state": .string(row.state.rawValue), "title": .string(row.title),
             "detail": .string(row.detail)]
        }
        func option(_ kind: IPhoneConnectionKind, ready: Bool) -> [String: JSONValue] {
            ["id": .string(kind.rawValue), "title": .string(IPhoneConnectionStrings.title(kind)),
             "needs": .string(IPhoneConnectionStrings.needs(kind)), "active": .bool(connection.connection == kind), "ready": .bool(ready)]
        }
        var cable = option(.cable, ready: connection.cableReady)
        cable["steps"] = .array(cableSteps)
        return ["preference": .string(connection.preference.rawValue), "active": .string(connection.connection.rawValue),
                "reason": .string(connection.reason.rawValue), "line": .string(connection.line),
                "options": .array([.object(cable), .object(option(.bluetooth, ready: bluetooth.isReady))])]
    }
}
