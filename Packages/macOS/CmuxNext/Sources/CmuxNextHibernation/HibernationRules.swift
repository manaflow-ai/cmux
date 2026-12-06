import CCmuxLayoutReducerFFI
package import Foundation

/// The browser hibernation pass's rules answered by the app's Rust library
/// (cmux-tui/crates/cmux-tab-discard `admission.rs`, with their tests) over the app FFI's JSON
/// channel (`cmux_layout_reducer_json`, ops `tab_discard_*`): which hidden pages a pass plans (the
/// neighbor, hover and agent graces), the gates a discard, a freeze and a prewarm restore pass, the
/// person's Hibernate Tab refusals, a pass's causes and deadline. `BrowserHibernation` keeps the
/// clocks and its per-page bookkeeping, sends each fact as seconds since it happened, and applies
/// the answer. A call the library does not answer keeps the page (nothing discards or freezes).
package nonisolated struct HibernationRules {
    package nonisolated init() {}

    package struct Gates: Encodable, Sendable {
        package var enabled: Bool
        package var discardsAutomatically: Bool
        package init(enabled: Bool, discardsAutomatically: Bool) {
            self.enabled = enabled
            self.discardsAutomatically = discardsAutomatically
        }
    }

    /// One page's hover: seconds since it, and the pages the hover budget still wakes.
    package struct Hover: Encodable, Sendable {
        package var hoveredFor: Double?
        package var budgetPages: Int
        package init(hoveredFor: Double?, budgetPages: Int) {
            self.hoveredFor = hoveredFor
            self.budgetPages = budgetPages
        }
    }

    /// One hidden page's facts at a pass (`tab_discard_admit`).
    package struct Page: Encodable, Sendable {
        package var key: String
        package var hiddenFor: Double?
        package var probing = false
        package var neighbor = false
        package var hover: Hover
        package var agentUsedFor: Double?
        package var leased = false
        package var workspaceDue = false
        package var keptFor: Double?
        package var exemption: String?
        package init(key: String, hiddenFor: Double?, hover: Hover) {
            self.key = key
            self.hiddenFor = hiddenFor
            self.hover = hover
        }
    }

    package enum Step: String, Decodable, Sendable { case skip, exempt, consider }

    /// What a pass does with one page, and the bookkeeping to apply.
    package struct Admission: Decodable, Sendable {
        package var key: String
        package var step: Step
        package var setExemption: HibernationPlanner.Exemption?
        package var clearExemption: Bool
        package var forgetHover: Bool
        package var forgetAgentUse: Bool
        package var mayDiscard: Bool
        package var recentlyKept: Bool
        package var forgetKept: Bool
    }

    package struct Admissions: Decodable, Sendable {
        package var pages: [Admission]
        package var graceEnds: Double?
    }

    package static func admit(_ gates: Gates, pages: [Page]) -> Admissions? {
        struct Request: Encodable { var enabled: Bool; var discardsAutomatically: Bool; var pages: [Page] }
        return call("tab_discard_admit", Request(enabled: gates.enabled, discardsAutomatically: gates.discardsAutomatically, pages: pages))
    }

    /// Whether a discard goes (`keep` nil) after a wait of its probe; `forgetHover` when its hover ended.
    package struct DiscardCheck: Decodable, Sendable {
        package var keep: HibernationPlanner.Exemption?
        package var forgetHover: Bool
    }

    package static func discardCheck(_ gates: Gates, user: Bool, leased: Bool, neighbor: Bool, hover: Hover,
                                     workspaceDue: Bool, agentUsedFor: Double?) -> DiscardCheck {
        struct Request: Encodable {
            var enabled: Bool, discardsAutomatically: Bool, user: Bool, leased: Bool, neighbor: Bool
            var hover: Hover, workspaceDue: Bool, agentUsedFor: Double?
        }
        let request = Request(enabled: gates.enabled, discardsAutomatically: gates.discardsAutomatically, user: user, leased: leased,
                              neighbor: neighbor, hover: hover, workspaceDue: workspaceDue, agentUsedFor: agentUsedFor)
        return call("tab_discard_discard_check", request) ?? DiscardCheck(keep: .disabled, forgetHover: false)
    }

    /// Whether a page may freeze; `forgetHover` when its hover ended.
    package struct FreezeCheck: Decodable, Sendable {
        package var may: Bool
        package var forgetHover: Bool
    }

    package static func mayFreeze(agentUsedFor: Double?, leased: Bool, neighbor: Bool, hover: Hover) -> FreezeCheck {
        struct Request: Encodable { var agentUsedFor: Double?, leased: Bool, neighbor: Bool, hover: Hover }
        return call("tab_discard_may_freeze", Request(agentUsedFor: agentUsedFor, leased: leased, neighbor: neighbor, hover: hover))
            ?? FreezeCheck(may: false, forgetHover: false)
    }

    package static func mayPrewarmRestore(_ gates: Gates, discardedByUser: Bool, hover: Bool, workspaceDue: Bool) -> Bool {
        struct Request: Encodable { var enabled: Bool, discardsAutomatically: Bool, discardedByUser: Bool, hover: Bool, workspaceDue: Bool }
        let request = Request(enabled: gates.enabled, discardsAutomatically: gates.discardsAutomatically,
                              discardedByUser: discardedByUser, hover: hover, workspaceDue: workspaceDue)
        return call("tab_discard_may_prewarm", request) ?? false
    }

    /// Why the person's Hibernate Tab does not discard the page; nil when it goes.
    package static func hibernateNowRefusal(canRestore: Bool, leased: Bool, showsFormSubmission: Bool) -> HibernationPlanner.Exemption? {
        struct Request: Encodable { var canRestore: Bool, leased: Bool, showsFormSubmission: Bool }
        struct Reply: Decodable { var refusal: HibernationPlanner.Exemption? }
        let reply: Reply? = call("tab_discard_hibernate_now", Request(canRestore: canRestore, leased: leased, showsFormSubmission: showsFormSubmission))
        return reply.map(\.refusal) ?? .disabled
    }

    /// Each due page's discard cause (by `hiddenFor`, in order) and the milliseconds until the
    /// pass runs again (nil: no deadline).
    package struct PassEnd: Decodable, Sendable {
        package var causes: [String]
        package var deadlineMs: Int64?
    }

    package static func passEnd(pressure: String, dueHiddenFor: [Double?], deadlines: [Double?]) -> PassEnd? {
        struct Due: Encodable { var hiddenFor: Double? }
        struct Request: Encodable { var pressure: String, due: [Due], deadlines: [Double?] }
        return call("tab_discard_pass_end", Request(pressure: pressure, due: dueHiddenFor.map(Due.init), deadlines: deadlines))
    }

    package static func measuresMemory(pressure: String, canMeasure: Bool, measuring: Bool, measuredFor: Double?) -> Bool {
        struct Request: Encodable { var pressure: String, canMeasure: Bool, measuring: Bool, measuredFor: Double? }
        return call("tab_discard_measures_memory", Request(pressure: pressure, canMeasure: canMeasure, measuring: measuring, measuredFor: measuredFor)) ?? false
    }

    private static func call<Request: Encodable, Reply: Decodable>(_ operation: String, _ request: Request) -> Reply? {
        guard let data = try? JSONEncoder().encode(request), let reply = callData(operation, data) else { return nil }
        return try? JSONDecoder().decode(Reply.self, from: reply)
    }

    /// One `cmux_layout_reducer_json` call, retried once at the size it asks for.
    private static func callData(_ operation: String, _ data: Data) -> Data? {
        var capacity = 4096
        for _ in 0..<2 {
            var output = [UInt8](repeating: 0, count: capacity); var outputLength = 0
            let code: Int32 = data.withUnsafeBytes { requestBytes in operation.withCString { operationCString in output.withUnsafeMutableBytes { outputBytes in cmux_layout_reducer_json(requestBytes.bindMemory(to: UInt8.self).baseAddress, data.count, operationCString, outputBytes.bindMemory(to: UInt8.self).baseAddress, outputBytes.count, &outputLength) } } }
            if code == CMUX_LAYOUT_REDUCER_ERR_BUFFER, outputLength > capacity {
                capacity = outputLength
                continue
            }
            guard code == CMUX_LAYOUT_REDUCER_OK, outputLength <= capacity else { return nil }
            return Data(output.prefix(outputLength))
        }
        return nil
    }
}

extension HibernationPlanner.Exemption: Decodable {}
