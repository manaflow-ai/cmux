internal import CCmuxDesignFFI
internal import CmuxNextCompat
public import Foundation

/// The Swift caller of the design system's rules (cmux-tui/crates/cmux-design-core): one JSON op,
/// `AREA.NAME` such as `launch.markName`, run by `cmux_design_call` (`include/cmux_design.h`,
/// module `CCmuxDesignFFI`). The rule lives in Rust; the Swift views ask it here and stay views.
/// A per-frame path never calls it: it reads a reply cached once (a table, a policy's durations).
///
///     let name: String = try DesignCore.call("launch.markName", ["name": "sidebar"])
public nonisolated struct DesignCore {
    public nonisolated init() {}
    /// An op's empty request (`{}`).
    public nonisolated struct Empty: Codable, Sendable, Equatable {
        public init() {}
    }

    /// Runs `op` on `request` (encoded as a JSON object) and decodes its reply as `Response`.
    public static func call<Request: Encodable, Response: Decodable>(_ op: String, _ request: Request) throws -> Response {
        let body: Data
        do {
            body = try JSONEncoder().encode(request)
        } catch {
            throw DesignCoreError(op: op, status: nil, detail: String(describing: error))
        }
        let reply = try callData(op, body)
        do {
            return try JSONDecoder().decode(Response.self, from: reply)
        } catch {
            throw DesignCoreError(op: op, status: nil, detail: String(describing: error))
        }
    }

    /// ``call(_:_:)`` for an op whose reply the app ships with: a failure is a broken build (the
    /// pinned library lacks the op or its shape), so it stops a debug build and is fatal.
    public static func value<Request: Encodable, Response: Decodable>(_ op: String, _ request: Request) -> Response {
        do {
            return try call(op, request)
        } catch {
            fatalError("design-core \(error)")
        }
    }

    static func callData(_ op: String, _ request: Data) throws -> Data {
        var out = CmuxDesignBytes(ptr: nil, len: 0)
        let status: Int32 = op.withCString { opPointer in
            request.withUnsafeBytes { raw in
                cmux_design_call(opPointer, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count, &out)
            }
        }
        BridgeByteMeter.record(op, sent: request.count, received: out.len)
        guard status == CMUX_DESIGN_OK else { throw DesignCoreError(op: op, status: status, detail: nil) }
        // The reply buffer is Rust's: copy it, then hand it back once.
        defer { cmux_design_bytes_free(out) }
        guard let pointer = out.ptr, out.len > 0 else { return Data() }
        return Data(bytes: pointer, count: out.len)
    }
}

/// Why a design-core op gave no reply: the C ABI's status (`CMUX_DESIGN_ERR_*`), or the JSON on
/// either side of it (`status` nil).
public nonisolated struct DesignCoreError: Error, Equatable, Sendable, CustomStringConvertible {
    public let op: String
    public let status: Int32?
    public let detail: String?

    public var description: String {
        "\(op): " + (status.map { "status \($0)" } ?? "json") + (detail.map { ": \($0)" } ?? "")
    }
}
