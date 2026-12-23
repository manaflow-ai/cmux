import Foundation

/// The person's answer to an iPhone Use question (`phone.approve`'s `decision`).
public enum IPhoneUseAnswer: String, Sendable, Hashable, CaseIterable {
    case once, session, always, deny, never

    public init?(wire: String) {
        switch wire.trimmingCharacters(in: .whitespaces) {
        case "once", "allowOnce": self = .once
        case "session", "allowSession": self = .session
        case "always", "allowAlways": self = .always
        case "deny": self = .deny
        case "never": self = .never
        default: return nil
        }
    }
}
