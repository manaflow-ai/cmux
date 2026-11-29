import CCmuxDesignFFI
public import Foundation
import os

// The design system's rules live in Rust, cmux-tui/crates/cmux-design-core (plan: cmuxterm-hq
// docs/rfd/drafts/why-swift.md, Swift stays a thin view). Each rule is a JSON op `AREA.NAME`
// (src/ops.rs, the area's `mod.rs`) behind the one C ABI `cmux_design_call` (module
// CCmuxDesignFFI, inside CCmuxAppFFI). Requests and replies are camelCase JSON.

/// One call into cmux-design-core: `DesignCore().call("overlay.cornerRadius", request)`.
public nonisolated struct DesignCore: Sendable {
    /// A failed op: the code from `cmux_design_call` (`CMUX_DESIGN_ERR_*`) or a reply that
    /// did not decode.
    public struct Failure: Error, Sendable, CustomStringConvertible {
        public let op: String
        public let detail: String
        public var description: String { "cmux-design-core \(op): \(detail)" }
    }

    public init() {}

    /// Runs `op` on `request`, decoding the reply as `Reply`. Throws on an unknown op, a request
    /// the op refuses or a reply that does not decode.
    public func tryCall<Request: Encodable, Reply: Decodable>(
        _ op: String, _ request: Request, as _: Reply.Type = Reply.self
    ) throws -> Reply {
        let body: Data
        do { body = try JSONEncoder().encode(request) } catch {
            throw Failure(op: op, detail: "request did not encode: \(error)")
        }
        var out = CmuxDesignBytes(ptr: nil, len: 0)
        let code = body.withUnsafeBytes { raw in
            cmux_design_call(op, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
        }
        defer { cmux_design_bytes_free(out) }
        guard code == CMUX_DESIGN_OK else { throw Failure(op: op, detail: "code \(code)") }
        let reply = out.ptr.map { Data(bytes: $0, count: out.len) } ?? Data()
        do { return try JSONDecoder().decode(Reply.self, from: reply) } catch {
            throw Failure(op: op, detail: "reply did not decode: \(error)")
        }
    }

    /// `tryCall`, with `fallback` when the op fails. The app builds every request itself, so a
    /// failure is a mismatch between this module and the pinned crate (a test catches it, the
    /// debug build stops on it), never a runtime state; the release build logs it and draws the
    /// fallback instead of trapping.
    public func call<Request: Encodable, Reply: Decodable>(
        _ op: String, _ request: Request, or fallback: @autoclosure () -> Reply
    ) -> Reply {
        do { return try tryCall(op, request, as: Reply.self) } catch {
            Self.log.error("\(String(describing: error), privacy: .public)")
            assertionFailure("\(error)")
            return fallback()
        }
    }

    /// An op that takes no request.
    public func call<Reply: Decodable>(_ op: String, or fallback: @autoclosure () -> Reply) -> Reply {
        call(op, Empty(), or: fallback())
    }

    private static let log = Logger(subsystem: "com.cmuxterm.next", category: "design-core")

    /// The empty request `{}`.
    public struct Empty: Encodable, Sendable { public init() {} }
}
