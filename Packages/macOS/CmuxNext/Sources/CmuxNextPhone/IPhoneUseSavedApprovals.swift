import Foundation

/// The person's remembered answers by phone id (`sim:<udid>`, `dev:<udid>`), as `cmux-phone-core` reads them.
public struct IPhoneUseSavedApprovals: Sendable, Hashable, Codable {
    public var always: [String]
    public var never: [String]

    public init(always: [String] = [], never: [String] = []) {
        self.always = always
        self.never = never
    }

    public func decision(_ phone: String) -> String? {
        if always.contains(where: { $0.caseInsensitiveCompare(phone) == .orderedSame }) { return "always" }
        if never.contains(where: { $0.caseInsensitiveCompare(phone) == .orderedSame }) { return "never" }
        return nil
    }

    public mutating func forget(_ phone: String) {
        always.removeAll { $0.caseInsensitiveCompare(phone) == .orderedSame }
        never.removeAll { $0.caseInsensitiveCompare(phone) == .orderedSame }
    }

    public mutating func set(_ phone: String, always allowed: Bool) {
        forget(phone)
        if allowed { always.append(phone) } else { never.append(phone) }
    }

    public var isEmpty: Bool { always.isEmpty && never.isEmpty }
}
