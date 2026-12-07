internal import CCmuxDesignFFI
package import CmuxNextCompat
public import Foundation

/// The design system's rules live in Rust (cmux-tui/crates/cmux-design-core); this is the one
/// Swift door to them. `cmux_design_call` runs one JSON op (`AREA.NAME`, listed in the crate's
/// `src/ops.rs`) and returns its reply. Swift keeps the views and the AppKit calls: it hands an
/// op the facts it read and does what the reply says. CmuxNextDesign re-exports this module, so
/// every Design file reaches it as `DesignCore`.
///
/// The ops are pure and total on their own inputs, so a failure is a pin or shape mismatch (the
/// app linked a CCmuxAppFFI without the op, or the request does not match it), never a runtime
/// state. Three ways in:
/// - ``call(_:_:as:)`` throws a ``Failure`` and lets the caller decide.
/// - ``value(_:_:as:else:)`` is for a reply the caller needs: debug builds stop on a mismatch
///   (assertionFailure); Release answers the neutral `fallback`, never a trap.
/// - ``Cache`` keeps replies for ops a hot path (layout, drawing) reads with a small set of
///   inputs. Its owner holds the instance; a hot path never calls per frame without one, or
///   holds the resolved value in a `static let` computed once.
public nonisolated struct DesignCore: Sendable {
    public init() {}

    /// An op the core refused or a reply that did not decode.
    public struct Failure: Error, CustomStringConvertible, Sendable {
        public let op: String
        /// The `cmux_design_call` status, or nil when the call succeeded and the JSON did not
        /// encode or decode.
        public let code: Int32?
        public let detail: String

        public var description: String {
            "cmux_design_call(\(op)) failed: \(code.map(String.init) ?? "json") \(detail)"
        }
    }

    // MARK: - Throwing

    /// Runs `op` on `request`, decoding the reply as `Reply`.
    public static func call<Request: Encodable, Reply: Decodable>(
        _ op: String, _ request: Request, as _: Reply.Type = Reply.self
    ) throws -> Reply {
        try decode(op, raw(op, encode(op, request)))
    }

    /// Runs `op` with an empty request (`{}`).
    public static func call<Reply: Decodable>(_ op: String, as _: Reply.Type = Reply.self) throws -> Reply {
        try decode(op, raw(op, emptyBody))
    }

    // MARK: - Needed replies

    /// ``call(_:_:as:)`` for a reply the caller needs. A failure stops debug builds and answers
    /// `fallback` (the neutral reply: no claim, no change, the input back) in Release.
    public static func value<Request: Encodable, Reply: Decodable>(
        _ op: String, _ request: Request, as _: Reply.Type = Reply.self,
        else fallback: @autoclosure () -> Reply
    ) -> Reply {
        do { return try call(op, request) } catch {
            assertionFailure("\(error) (a CCmuxAppFFI pin without the op?)")
            return fallback()
        }
    }

    /// ``value(_:_:as:else:)`` with an empty request.
    public static func value<Reply: Decodable>(
        _ op: String, as _: Reply.Type = Reply.self, else fallback: @autoclosure () -> Reply
    ) -> Reply {
        value(op, Empty(), else: fallback())
    }

    // MARK: - Instance forms

    /// The reply, or nil on any failure. For callers that hold a `DesignCore` value.
    public func call<Request: Encodable, Reply: Decodable>(
        _ op: String, _ request: Request, as _: Reply.Type = Reply.self
    ) -> Reply? {
        try? Self.call(op, request)
    }

    /// ``value(_:_:as:else:)`` for callers that hold a `DesignCore` value.
    public func value<Request: Encodable, Reply: Decodable>(
        _ op: String, _ request: Request, as _: Reply.Type = Reply.self,
        else fallback: @autoclosure () -> Reply
    ) -> Reply {
        Self.value(op, request, else: fallback())
    }

    // MARK: - Cache

    /// Replies kept per distinct (`op`, request), for ops whose inputs are a small set (theme
    /// colours, density settings, metric keys), so a hot path pays one dictionary lookup after
    /// the first read. Bounded: a caller that feeds unbounded inputs cannot grow it forever.
    /// The owner (a model, a store, a view's coordinator) holds the instance and injects it.
    public final class Cache: Sendable {
        private let limit: Int
        private let replies = Mutex<[Key: any Sendable]>([:])
        private let keyedReplies = Mutex<[RequestKey: any Sendable]>([:])

        public init(limit: Int = 4096) { self.limit = max(1, limit) }

        /// The kept reply for a request that is its own key, or the op's answer kept for next time. A hit hashes
        /// the request and never encodes it: the JSON-keyed form below builds an encoder and encodes the request on
        /// every read, which was most of a hit's cost on a layout's hot path (4.6% of a window resize step's main
        /// thread, try5 window drags, 2026-12-02). Swift picks this form for every Hashable request. The ops are
        /// pure on their request, so equal requests get equal replies. A fallback is not kept, so a later read
        /// retries the op.
        public func value<Request: Encodable & Hashable & Sendable, Reply: Decodable & Sendable>(
            _ op: String, _ request: Request, as _: Reply.Type = Reply.self,
            else fallback: @autoclosure () -> Reply
        ) -> Reply {
            let key = RequestKey(op: op, request: request)
            // Unwrap the lookup before the cast: a miss (`nil` of `(any Sendable)?`) cast `as? Reply` succeeds as
            // `.some(nil)` when Reply is itself Optional, so every miss of an optional reply (`wallpaper.accentHue`)
            // answered nil without calling the op (#72683; Art Color lost every work's hue).
            if let stored = keyedReplies.withLock({ $0[key] }), let hit = stored as? Reply { return hit }
            let reply: Reply
            do { reply = try DesignCore.call(op, request) } catch {
                assertionFailure("\(error) (a CCmuxAppFFI pin without the op?)")
                return fallback()
            }
            keyedReplies.withLock { replies in
                if replies.count >= limit { replies.removeAll(keepingCapacity: true) }
                replies[key] = reply
            }
            return reply
        }

        /// The kept reply, or ``DesignCore/value(_:_:as:else:)``'s answer kept for next time.
        /// A fallback is not kept, so a later read retries the op.
        public func value<Request: Encodable, Reply: Decodable & Sendable>(
            _ op: String, _ request: Request, as _: Reply.Type = Reply.self,
            else fallback: @autoclosure () -> Reply
        ) -> Reply {
            let body: Data
            do { body = try DesignCore.encode(op, request) } catch {
                assertionFailure("\(error)")
                return fallback()
            }
            let key = Key(op: op, body: body)
            if let stored = replies.withLock({ $0[key] }), let hit = stored as? Reply { return hit }
            let reply: Reply
            do { reply = try DesignCore.decode(op, DesignCore.raw(op, body)) } catch {
                assertionFailure("\(error) (a CCmuxAppFFI pin without the op?)")
                return fallback()
            }
            replies.withLock { replies in
                if replies.count >= limit { replies.removeAll(keepingCapacity: true) }
                replies[key] = reply
            }
            return reply
        }

        /// ``value(_:_:as:else:)`` with an empty request.
        public func value<Reply: Decodable & Sendable>(
            _ op: String, as type: Reply.Type = Reply.self, else fallback: @autoclosure () -> Reply
        ) -> Reply {
            value(op, Empty(), as: type, else: fallback())
        }

        private struct Key: Hashable, Sendable {
            let op: String
            let body: Data
        }

        /// An op and a Hashable request: equal when the op and the request are (a request of another type never is).
        private struct RequestKey: Hashable, Sendable {
            let op: String
            let request: any Hashable & Sendable

            static func == (lhs: Self, rhs: Self) -> Bool { lhs.op == rhs.op && same(lhs.request, rhs.request) }

            func hash(into hasher: inout Hasher) {
                hasher.combine(op)
                hasher.combine(request)
            }

            private static func same<Request: Hashable>(_ request: Request, _ other: any Hashable) -> Bool {
                (other as? Request) == request
            }
        }
    }

    // MARK: - Internals

    private struct Empty: Encodable {}

    private static let emptyBody = Data("{}".utf8)

    static func encode<Request: Encodable>(_ op: String, _ request: Request) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        do { return try encoder.encode(request) } catch {
            throw Failure(op: op, code: nil, detail: "encode: \(error)")
        }
    }

    static func decode<Reply: Decodable>(_ op: String, _ data: Data) throws -> Reply {
        do { return try JSONDecoder().decode(Reply.self, from: data) } catch {
            throw Failure(op: op, code: nil, detail: "decode: \(error)")
        }
    }

    /// The reply's JSON bytes for `body` (a JSON object); `null` for an empty reply.
    static func raw(_ op: String, _ body: Data) throws -> Data {
        var out = CmuxDesignBytes(ptr: nil, len: 0)
        let code: Int32 = bridgeCall("design." + op) {
            body.withUnsafeBytes { bytes in
                op.withCString { cmux_design_call($0, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &out) }
            }
        }
        defer { cmux_design_bytes_free(out) }
        BridgeByteMeter.record("design.\(op)", sent: body.count, received: out.len)
        guard code == CMUX_DESIGN_OK else { throw Failure(op: op, code: code, detail: "") }
        guard let ptr = out.ptr, out.len > 0 else { return Data("null".utf8) }
        return Data(bytes: ptr, count: out.len)
    }
}
