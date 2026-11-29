package import CCmuxDesignFFI
package import CmuxNextCompat
public import Foundation

/// The design system's rules live in Rust (cmux-tui/crates/cmux-design-core); this is the one
/// Swift door to them: `cmux_design_call` runs a JSON op (`AREA.NAME`) and returns its reply.
///
/// Callers on a hot path (layout, drawing) never call per frame: they read through
/// ``cached(_:_:as:)``, which runs an op once per distinct request and keeps the reply, or hold
/// the resolved value in a `static let`.
public nonisolated struct DesignCore {
    public nonisolated init() {}

    /// An op the core refused: unknown op (a stale CCmuxAppFFI pin), bad JSON, a null or a panic.
    public struct Failure: Error, CustomStringConvertible {
        public let op: String
        public let code: Int32
        public var description: String { "cmux_design_call(\(op)) failed: \(code)" }
    }

    /// Runs `op` on `request`, decoding the reply as `Reply`.
    public static func call<Request: Encodable, Reply: Decodable>(
        _ op: String, _ request: Request, as _: Reply.Type = Reply.self
    ) throws -> Reply {
        try decode(op, raw(op, encoder.encode(request)))
    }

    /// Runs `op` with an empty request (`{}`).
    public static func call<Reply: Decodable>(_ op: String, as _: Reply.Type = Reply.self) throws -> Reply {
        try decode(op, raw(op, Data()))
    }

    /// ``call(_:_:as:)`` once per distinct (`op`, request): the reply is kept for the process's
    /// life, so a token read on a hot path costs one dictionary lookup after the first. Only for
    /// ops whose inputs are a small set (theme colours, density settings, metric keys).
    public static func cached<Request: Encodable, Reply: Decodable & Sendable>(
        _ op: String, _ request: Request, as _: Reply.Type = Reply.self
    ) -> Reply {
        let body: Data
        do { body = try encoder.encode(request) } catch { fatalError("DesignCore \(op): \(error)") }
        let key = CacheKey(op: op, body: body)
        if let hit = cache.withLock({ $0[key] }) as? Reply { return hit }
        let reply: Reply
        do { reply = try decode(op, raw(op, body)) } catch {
            // A missing op is a CCmuxAppFFI pin that predates the Rust; a crash names it at once.
            fatalError("DesignCore \(op): \(error)")
        }
        cache.withLock { cache in
            if cache.count >= cacheLimit { cache.removeAll(keepingCapacity: true) }
            cache[key] = reply
        }
        return reply
    }

    /// ``cached(_:_:as:)`` with an empty request.
    public static func cached<Reply: Decodable & Sendable>(_ op: String, as type: Reply.Type = Reply.self) -> Reply {
        cached(op, Empty(), as: type)
    }

    // MARK: - Internals

    private struct Empty: Encodable {}

    private struct CacheKey: Hashable, Sendable {
        let op: String
        let body: Data
    }

    /// A bound, so a caller that feeds unbounded inputs (an animated colour) cannot grow it forever.
    private static let cacheLimit = 4096
    private static let cache = Mutex<[CacheKey: any Sendable]>([:])

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return encoder
    }()

    private static func raw(_ op: String, _ body: Data) throws -> Data {
        var out = CmuxDesignBytes(ptr: nil, len: 0)
        let code: Int32 = body.withUnsafeBytes { bytes in
            let base = bytes.bindMemory(to: UInt8.self).baseAddress
            return op.withCString { cmux_design_call($0, base, bytes.count, &out) }
        }
        BridgeByteMeter.record(op, sent: body.count, received: out.len)
        defer { cmux_design_bytes_free(out) }
        guard code == CMUX_DESIGN_OK else { throw Failure(op: op, code: code) }
        guard let ptr = out.ptr, out.len > 0 else { return Data("null".utf8) }
        return Data(bytes: ptr, count: out.len)
    }

    private static func decode<Reply: Decodable>(_ op: String, _ data: Data) throws -> Reply {
        try JSONDecoder().decode(Reply.self, from: data)
    }
}
