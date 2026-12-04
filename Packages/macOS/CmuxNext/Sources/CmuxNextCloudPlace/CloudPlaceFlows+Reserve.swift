import Foundation

/// Session Info's AutoCloud slider row (RFD 0072): Swift carries the facts, Rust (`cloud_hybrid_reserve_row`) decides.
extension CloudPlaceFlows {
    /// Session Info's AutoCloud slider row (RFD 0072): Rust's stop for `keep` and the agents' share in ``lastVerdict``
    /// (`cloud_hybrid_reserve_row`); nil when Rust answers nothing (an FFI without the op).
    func reserveRow(session: String, keep: Double?) -> Any? {
        guard let request = Self.reserveRowRequest(session: session, keep: keep, verdict: lastVerdict),
              let reply = core("cloud_hybrid_reserve_row", request) else { return nil }
        return Self.reserveRowAnswer(reply)
    }

    /// `{session, keep?, verdict?}` for `cloud_hybrid_reserve_row`, off the main actor.
    nonisolated static func reserveRowRequest(session: String, keep: Double?, verdict: Data?) -> Data? {
        var facts: [String: Any] = ["session": session]
        if let keep { facts["keep"] = keep }
        if let verdict, let object = try? JSONSerialization.jsonObject(with: verdict) { facts["verdict"] = object }
        guard JSONSerialization.isValidJSONObject(facts) else { return nil }
        return try? JSONSerialization.data(withJSONObject: facts)
    }

    /// Rust's reserve row (seven small fields), off the main actor.
    nonisolated static func reserveRowAnswer(_ reply: Data) -> Any? { try? JSONSerialization.jsonObject(with: reply) }
}
