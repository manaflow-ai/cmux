internal import CmuxNextHomeModel

/// Runs the Rust `chief_engine` op `op` (cmux-home-rules `chief_engine/`) on `input`; a failed call is a bug
/// (asserted in debug) and answers `fallback`, the most conservative reply.
nonisolated func chiefEngineRule<In: Encodable, Out: Decodable>(_ op: String, _ input: In, fallback: @autoclosure () -> Out) -> Out {
    do { return try HomeRules.call("chief_engine." + op, input) } catch { assertionFailure("\(error)"); return fallback() }
}
