public import CmuxNextPhone
public import CmuxNextSettings

/// Settings › Computer Use › iPhone Use's list (`iphone_use` in the page's host lists): every saved answer, Always
/// Allow or Never, with the phone's name when this Mac sees it. Each row's Forget runs `phone.approval.forget`.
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

    /// The page's `iphone_use` value: `{approvals: [{phone_id, name, decision}]}`.
    public static func hostList(_ phones: PhoneService) -> JSONValue {
        ["approvals": .array(rows(phones).map { ["phone_id": .string($0.phoneID), "name": .string($0.name), "decision": .string($0.decision)] })]
    }
}
