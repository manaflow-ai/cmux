import CCmuxSettingsFFI
import CmuxNextCompat
import Foundation

/// The settings reads Rust answers (cmux-tui/crates/cmux-config/src/app_ops, linked through
/// CCmuxAppFFI as `cmux_settings_call`): parse, validation and defaults live there once; this
/// module keeps the AppKit apply side.
public nonisolated struct SettingsRust {
    public nonisolated init() {}
    /// Why an op gave no reply: a bad request or an op this library does not have.
    public struct Failure: Error, Sendable, Equatable {
        public let status: Int32
    }

    /// Runs `op` on `request` and decodes the reply.
    ///
    /// - Parameters:
    ///   - op: The op's name, such as `jsonc.parse`.
    ///   - request: A JSON object.
    /// - Returns: The reply object.
    public static func call(_ op: String, _ request: JSONValue) throws -> JSONValue {
        let body = Array(request.compactText.utf8)
        var out = CmuxSettingsBytes(ptr: nil, len: 0)
        let status = bridgeCall("settings." + op) {
            op.withCString { operation in
                body.withUnsafeBufferPointer { bytes in
                    cmux_settings_call(operation, bytes.baseAddress, bytes.count, &out)
                }
            }
        }
        BridgeByteMeter.record(op, sent: body.count, received: out.len)
        defer { cmux_settings_bytes_free(out) }
        guard status == 0, let pointer = out.ptr else { throw Failure(status: status) }
        return try JSONValue.parse(Data(bytes: pointer, count: out.len))
    }

    /// ``call(_:_:)`` for an op whose request is well formed by construction: a failure is a
    /// programming error, answered as `{}`.
    public static func answer(_ op: String, _ request: JSONValue) -> JSONValue {
        (try? call(op, request)) ?? .object([:])
    }

    /// `value` as an op's request member: a Codable model goes to Rust in its serde shape.
    public static func json(_ value: some Encodable) -> JSONValue {
        (try? JSONValue.parse(JSONEncoder().encode(value))) ?? .null
    }

    /// A reply member as `T`; nil when it is missing or of another shape.
    public static func decode<T: Decodable>(_ value: JSONValue?, as _: T.Type = T.self) -> T? {
        value.flatMap { try? JSONDecoder().decode(T.self, from: Data($0.compactText.utf8)) }
    }

    /// Renders the DEV build chrome mark via Rust `dev_build_mark.render`.
    public static func devBuildMark() -> JSONValue {
        let identity = BuildIdentity(bundle: .main)
        let payload: [String: JSONValue] = [
            "is_dev": .bool(identity.kind == .dev),
            "bundle_id": .string(identity.bundleID ?? ""),
            "tag": .string(identity.tag ?? ""),
            "now": .number(Date().timeIntervalSince1970),
            "locale": .string(Locale.current.identifier),
            "time_zone": .string(TimeZone.current.identifier),
            "info": JSONValue(foundation: Bundle.main.infoDictionary ?? [:]) ?? .null,
        ]
        return answer("dev_build_mark.render", .object(payload))
    }
}
