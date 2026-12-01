public import Foundation

/// The chat rules in Rust (cmux-tui/crates/cmux-home-rules, area `chat`): a Chief thought's headline
/// and the Chiefs that answer a message. This package links no Rust binary: whoever makes a
/// ``HomeStore`` or ``MockHomeSource`` hands it the caller its app links (plans/cmux-next/mobile-rust-core.md, slice 2):
///
///     HomeChatRules { op, json in try homeJson(operation: op, request: json) }   // iPhone, CmuxMobileFFI
///     HomeChatRules(HomeRules.callJSON)                                          // Mac, cmux-app-ffi
///
/// ``process()`` (the default off iOS, and in `swift test`) asks `cmux-home-rules-call`, the same ops
/// over stdin, named by `CMUX_HOME_RULES_CALL` or found in the cmux-tui cargo target.
public struct HomeChatRules: Sendable {
    /// Runs one `AREA.NAME` op on a JSON object and returns its reply's JSON.
    public typealias Caller = @Sendable (_ operation: String, _ request: String) throws -> String

    private let call: Caller?

    /// Rules that ask `call`.
    public init(_ call: @escaping Caller) { self.call = call }

    private init(optional call: Caller?) { self.call = call }

    /// Rules that answer nothing (no headline, no responders): an app that links no rules library yet.
    public static let none = HomeChatRules(optional: nil)

    /// `cmux-home-rules-call` as a child process, started at the first ask; ``none`` on iOS or without the binary.
    public static func process() -> HomeChatRules { HomeChatRules(optional: HomeRulesProcess.caller()) }

    /// Most characters a thought's headline keeps (`chat::thought::HEADLINE_LIMIT`).
    public static let thoughtHeadlineLimit = 72

    /// The headline of one of the Chief's thoughts: its last bold heading line, else its last
    /// sentence, as plain text of at most ``thoughtHeadlineLimit`` characters. Nil for a thought with
    /// no words, or with no caller (``none``).
    public func thoughtHeadline(_ text: String) -> String? {
        struct Request: Encodable { var text: String }
        struct Reply: Decodable { var headline: String? }
        let reply: Reply? = ask("chat.thoughtHeadline", Request(text: text))
        return reply?.headline
    }

    /// The Chiefs that answer a message under `policy`, in the conversation's order.
    public func chiefResponders(_ policy: ChiefReplyPolicy, among participants: [Participant],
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

    private func ask<In: Encodable, Out: Decodable>(_ op: String, _ input: In) -> Out? {
        guard let call else { return nil }
        do {
            let request = try String(decoding: JSONEncoder().encode(input), as: UTF8.self)
            return try JSONDecoder().decode(Out.self, from: Data(call(op, request).utf8))
        } catch {
            FileHandle.standardError.write(Data("HomeChatRules: \(op): \(error)\n".utf8))
            return nil
        }
    }
}
