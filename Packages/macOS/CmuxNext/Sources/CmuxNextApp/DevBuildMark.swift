import CCmuxSettingsFFI
import Foundation
import SwiftUI

/// The DEV build mark for the window chrome. View glue only: Rust decides the DEV gate, the stamped fields, the
/// labels, the details and the line (`dev_build_mark.parse` and `dev_build_mark.line` through `cmux_settings_call`).
/// Swift passes the bundle values in and the formatted build times (Foundation's localized rendering) out.
struct DevBuildMark: View, Equatable, Sendable {
    private struct Reply: Decodable {
        let commit: String?
        let dirty: Bool
        let slot: String?
        let branch: String?
        let built: String?
        let details: String
    }
    private struct Line: Decodable { let line: String }

    private let commit: String?
    private let dirty: Bool
    private let slot: String?
    private let branch: String?
    private let built: Date?
    let details: String

    init?(info: [String: Any], identity: BuildIdentity) {
        let values = info.compactMapValues { value -> Any? in
            if let text = value as? String { return text }
            return value as? Bool
        }
        let request: [String: Any] = ["is_dev": identity.kind == .dev, "bundle_id": identity.bundleID ?? NSNull(), "tag": identity.tag ?? NSNull(), "info": values]
        guard let data = Self.call("dev_build_mark.parse", request), let reply = try? JSONDecoder().decode(Reply?.self, from: data), let reply else { return nil }
        commit = reply.commit; dirty = reply.dirty; slot = reply.slot; branch = reply.branch
        built = reply.built.flatMap { ISO8601DateFormatter().date(from: $0) }; details = reply.details
    }

    func line(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        let shortTime = built.map { $0.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)) }
        let longTime = built.map { $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)) }
        let request: [String: Any] = ["commit": commit ?? NSNull(), "dirty": dirty, "slot": slot ?? NSNull(), "branch": branch ?? NSNull(),
                                      "built_unix": built?.timeIntervalSince1970 ?? NSNull(), "now_unix": now.timeIntervalSince1970,
                                      "offset": calendar.timeZone.secondsFromGMT(for: now), "built_short": shortTime ?? NSNull(), "built_long": longTime ?? NSNull()]
        guard let data = Self.call("dev_build_mark.line", request), let line = try? JSONDecoder().decode(Line.self, from: data) else { return "" }
        return line.line
    }

    var body: some View {
        Text(line()).help(details)
    }

    private static func call(_ op: String, _ request: [String: Any]) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        var out = CmuxSettingsBytes(ptr: nil, len: 0)
        let status = op.withCString { operation in body.withUnsafeBytes { bytes in cmux_settings_call(operation, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, &out) } }
        guard status == CMUX_SETTINGS_OK, let ptr = out.ptr else { return nil }
        defer { cmux_settings_bytes_free(out) }
        return Data(bytes: ptr, count: out.len)
    }
}
