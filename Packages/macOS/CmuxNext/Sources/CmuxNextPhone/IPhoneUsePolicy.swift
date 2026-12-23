public import Foundation

/// Setting `iphoneUse.mode`: what agents may do with the phones this Mac sees (plans/cmux-next/iphone-use.md).
public enum IPhoneUseMode: String, Sendable, Hashable, CaseIterable {
    case off, askEveryTime, approvedPhones, fullAccess

    public static let `default`: IPhoneUseMode = .approvedPhones
}

/// What an agent's phone call does with the phone (`cmux-phone-core`'s `iphone_use::Access`).
public enum IPhoneUseAccess: String, Sendable, Hashable {
    /// Lists phones or reads one's state (no screen contents).
    case discover
    /// Sees the screen: a screenshot or the accessibility tree.
    case look
    /// Touches, keys, buttons, URLs, apps, booting.
    case act
}

/// The rules of iPhone Use: the decision and the answers are `cmux-phone-core`'s (`iphone_use_decide`,
/// `iphone_use_answer`). A linked rules library from before them (the app FFI pin lags the Rust) gets the
/// same rules here, so the app asks rather than acts without a decision.
public struct IPhoneUseRules {
    public init() {}
    public static func decide(mode: IPhoneUseMode, phone: PhoneDeviceID, access: IPhoneUseAccess,
                              saved: IPhoneUseSavedApprovals, session: Set<String>) -> IPhoneUseDecision {
        let fields: [String: Any] = ["mode": mode.rawValue, "phone": phone.description, "access": access.rawValue,
                                     "saved": PhoneRules.field(saved), "session": session.sorted()]
        if let reply = PhoneRules.ask("iphone_use_decide", fields), let decision = reply["decision"] as? String {
            switch decision {
            case "allow": return .allow
            case "ask": return .ask(remember: reply["remember"] as? Bool ?? false)
            default:
                return .deny(code: reply["reason"] as? String ?? "denied",
                             message: reply["message"] as? String ?? PhoneError.iPhoneUseRefused.description)
            }
        }
        return fallbackDecide(mode: mode, phone: phone, access: access, saved: saved, session: session)
    }

    /// The rules of `iphone_use::decide` for a linked library without them.
    static func fallbackDecide(mode: IPhoneUseMode, phone: PhoneDeviceID, access: IPhoneUseAccess,
                               saved: IPhoneUseSavedApprovals, session: Set<String>) -> IPhoneUseDecision {
        if access == .discover { return .allow }
        if mode == .off {
            return .deny(code: "iphone_use_off", message: "iPhone Use is off on this Mac. The person can turn it on in Settings > iPhone Use (setting iphoneUse.mode).")
        }
        switch saved.decision(phone.description) {
        case "never": return .deny(code: "phone_never_allowed", message: "The person chose Never for this phone. They can change it in Settings > iPhone Use.")
        case "always": return .allow
        default: break
        }
        if session.contains(phone.description) { return .allow }
        switch mode {
        case .fullAccess: return .allow
        case .approvedPhones: return phone.mode == .device || phone.mode == .androidDevice ? .ask(remember: true) : .allow
        case .askEveryTime: return .ask(remember: false)
        case .off: return .deny(code: "iphone_use_off", message: "iPhone Use is off on this Mac.")
        }
    }

    /// What `answer` does: whether this call goes, whether the agent session keeps an approval for the phone, and
    /// the saved approvals after it. An Always or Never to a question that offered no remembering counts for the
    /// session only.
    public static func apply(_ answer: IPhoneUseAnswer, phone: PhoneDeviceID, remember: Bool,
                             saved: IPhoneUseSavedApprovals) -> (allowed: Bool, session: Bool, saved: IPhoneUseSavedApprovals) {
        let fields: [String: Any] = ["phone": phone.description, "decision": answer.rawValue, "remember": remember,
                                     "saved": PhoneRules.field(saved)]
        struct Reply: Decodable { let allowed: Bool; let session: Bool; let saved: IPhoneUseSavedApprovals }
        if let reply = try? PhoneRules.reply(Reply.self, "iphone_use_answer", fields, what: "the answer") {
            return (reply.allowed, reply.session, reply.saved)
        }
        var next = saved
        switch answer {
        case .once: return (true, false, next)
        case .session: return (true, true, next)
        case .always:
            if remember { next.set(phone.description, always: true) }
            return (true, true, next)
        case .deny: return (false, false, next)
        case .never:
            if remember { next.set(phone.description, always: false) }
            return (false, false, next)
        }
    }

    /// `saved` without `phone`'s remembered answer (`iphone_use_forget`).
    public static func forget(_ phone: String, saved: IPhoneUseSavedApprovals) -> IPhoneUseSavedApprovals {
        struct Reply: Decodable { let saved: IPhoneUseSavedApprovals }
        let fields: [String: Any] = ["phone": phone, "saved": PhoneRules.field(saved)]
        if let reply = try? PhoneRules.reply(Reply.self, "iphone_use_forget", fields, what: "the saved approvals") { return reply.saved }
        var next = saved
        next.forget(phone)
        return next
    }
}
