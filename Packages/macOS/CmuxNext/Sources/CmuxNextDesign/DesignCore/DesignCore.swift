internal import CCmuxDesignFFI
import Foundation

/// The design system's rules in Rust (cmux-tui/crates/cmux-design-core): one JSON op
/// (`AREA.NAME`, `src/ops.rs`) through the C ABI `cmux_design_call`. Swift keeps the views and
/// the AppKit calls; it hands an op the facts it read and does what the reply says.
public nonisolated struct DesignCore: Sendable {
    public init() {}

    /// The op's reply, decoded; nil when the op is unknown, the request is not what it takes,
    /// or the reply does not decode. The ops are pure and total on their own inputs, so a nil is a
    /// pin or shape mismatch, never a runtime state.
    public func call<Req: Encodable, Resp: Decodable>(_ op: String, _ request: Req,
                                                     as _: Resp.Type = Resp.self) -> Resp? {
        guard let body = try? JSONEncoder().encode(request), let reply = raw(op, body) else { return nil }
        return try? JSONDecoder().decode(Resp.self, from: reply)
    }

    /// `call` for an op whose reply the caller needs. A nil there is a pin mismatch (the app linked
    /// a CCmuxAppFFI without the op), so debug builds stop on it; Release answers `fallback`, the
    /// neutral reply (no claim, no change, the input back), never a trap.
    public func value<Req: Encodable, Resp: Decodable>(_ op: String, _ request: Req, as _: Resp.Type = Resp.self,
                                                      else fallback: @autoclosure () -> Resp) -> Resp {
        if let reply: Resp = call(op, request) { return reply }
        assertionFailure("cmux-design-core op \(op) failed (a CCmuxAppFFI pin without it?)")
        return fallback()
    }

    /// The reply's JSON bytes for `body` (a JSON object), or nil on any error code.
    func raw(_ op: String, _ body: Data) -> Data? {
        var out = CmuxDesignBytes(ptr: nil, len: 0)
        defer { cmux_design_bytes_free(out) }
        let code = body.withUnsafeBytes { buffer in
            cmux_design_call(op, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, &out)
        }
        guard code == CMUX_DESIGN_OK, let pointer = out.ptr else { return nil }
        return Data(bytes: pointer, count: out.len)
    }
}
