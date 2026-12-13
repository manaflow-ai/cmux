import CCmuxSettingsFFI
public import CmuxNextCompat
public import Foundation

/// The DEV build mark for the window chrome. FFI glue only: Rust decides the DEV gate, the line, the details and the
/// time formatting (`dev_build_mark.render` through `cmux_settings_call`).
public nonisolated struct DevBuildMark: Equatable, Sendable {
    public let line: String
    public let details: String

    public init?(info: [String: Any], identity: BuildIdentity, now: Date = Date()) {
        let request: [String: Any] = ["is_dev": identity.kind == .dev, "bundle_id": identity.bundleID ?? "", "tag": identity.tag ?? "", "now": now.timeIntervalSince1970, "locale": Locale.current.identifier, "time_zone": TimeZone.current.identifier, "info": info.filter { $0.value is String || $0.value is Bool }]
        var out = CmuxSettingsBytes(ptr: nil, len: 0)
        guard let body = try? JSONSerialization.data(withJSONObject: request), body.withUnsafeBytes({ cmux_settings_call("dev_build_mark.render", $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &out) }) == CMUX_SETTINGS_OK, let ptr = out.ptr else { return nil }
        defer { cmux_settings_bytes_free(out) }
        struct Reply: Decodable { let line: String; let details: String }
        guard let reply = try? JSONDecoder().decode(Reply?.self, from: Data(bytes: ptr, count: out.len)) else { return nil }
        line = reply.line; details = reply.details
    }
}
