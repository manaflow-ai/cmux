public import Foundation
#if canImport(os)
import os
#endif

/// The chat rules in Rust (cmux-tui/crates/cmux-home-rules, area `chat`): a Chief thought's headline
/// and the Chiefs that answer a message. This package links no Rust binary; each app installs the
/// caller it links once at launch (plans/cmux-next/mobile-rust-core.md, slice 2):
///
///     HomeChatRules.install { op, json in try homeJson(operation: op, request: json) }   // iPhone, CmuxMobileFFI
///     HomeChatRules.install(HomeRules.callJSON)                                          // Mac, cmux-app-ffi
///
/// `swift test` installs nothing: off iOS the rules fall back to `cmux-home-rules-call` (the same ops
/// over stdin), named by `CMUX_HOME_RULES_CALL` or found in the cmux-tui cargo target.
public enum HomeChatRules {
    /// Runs one `AREA.NAME` op on a JSON object and returns its reply's JSON.
    public typealias Caller = @Sendable (_ operation: String, _ request: String) throws -> String

    /// Most characters a thought's headline keeps (`chat::thought::HEADLINE_LIMIT`).
    public static let thoughtHeadlineLimit = 72

    /// Sets the caller every rule below asks; the last install wins.
    public static func install(_ caller: @escaping Caller) {
        Installed.set(caller)
    }

    /// The headline of one of the Chief's thoughts: its last bold heading line, else its last
    /// sentence, as plain text of at most ``thoughtHeadlineLimit`` characters. Nil for a thought with
    /// no words, or with no caller.
    public static func thoughtHeadline(_ text: String) -> String? {
        struct Request: Encodable { var text: String }
        struct Reply: Decodable { var headline: String? }
        let reply: Reply? = ask("chat.thoughtHeadline", Request(text: text))
        return reply?.headline
    }

    /// The Chiefs that answer a message under `policy`, in the conversation's order.
    public static func chiefResponders(_ policy: ChiefReplyPolicy, among participants: [Participant],
                                       author: ParticipantID, mentioned: Set<ParticipantID> = [],
                                       repliedTo: ParticipantID? = nil) -> [ParticipantID] {
        struct Request: Encodable {
            var policy: ChiefReplyPolicy
            var participants: [Participant]
            var author: ParticipantID
            var mentioned: [ParticipantID]
            var repliedTo: ParticipantID?
        }
        struct Reply: Decodable { var responders: [ParticipantID] }
        let request = Request(policy: policy, participants: participants, author: author,
                              mentioned: participants.map(\.id).filter(mentioned.contains), repliedTo: repliedTo)
        let reply: Reply? = ask("chat.chiefResponders", request)
        return reply?.responders ?? []
    }

    private static func ask<In: Encodable, Out: Decodable>(_ op: String, _ input: In) -> Out? {
        guard let caller = Installed.caller() else { return nil }
        do {
            let request = try String(decoding: JSONEncoder().encode(input), as: UTF8.self)
            return try JSONDecoder().decode(Out.self, from: Data(caller(op, request).utf8))
        } catch {
            Installed.report("\(op): \(error)")
            return nil
        }
    }

    /// The installed caller, under one lock (the portable `OSAllocatedUnfairLock`, no `@unchecked`).
    private enum Installed {
        private struct State: Sendable {
            var caller: Caller?
            var reported = false
        }

        private static let state = OSAllocatedUnfairLock(initialState: State())

        static func set(_ caller: @escaping Caller) {
            state.withLock { $0.caller = caller }
        }

        static func caller() -> Caller? {
            state.withLock { state in
                if state.caller == nil { state.caller = HomeRulesProcess.fallback() }
                return state.caller
            }
        }

        static func report(_ problem: String) {
            let first = state.withLock { state in
                defer { state.reported = true }
                return !state.reported
            }
            if first { FileHandle.standardError.write(Data("HomeChatRules: \(problem)\n".utf8)) }
        }
    }
}
