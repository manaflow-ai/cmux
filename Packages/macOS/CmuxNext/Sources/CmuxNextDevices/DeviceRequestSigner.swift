import CmuxNextCompat
import CryptoKit
public import Foundation

/// Device-signed requests (PROTOCOL.md, Identity): `X-Device-Id`,
/// `X-Device-Ts` and `X-Device-Sig`, the signature over
/// `"<METHOD>\n<path+query>\n<ts>\n<hex sha256 of body or empty>"`.
public struct DeviceRequestSigner: Sendable {
    public static let idHeader = "X-Device-Id"
    public static let timestampHeader = "X-Device-Ts"
    public static let signatureHeader = "X-Device-Sig"

    public let identity: DeviceIdentity
    let now: @Sendable () -> Date

    public init(identity: DeviceIdentity, now: @escaping @Sendable () -> Date = { Date() }) {
        self.identity = identity
        self.now = now
    }

    /// The string a device signs. The body line is the lowercase hex SHA-256
    /// of the body bytes, or empty when there is no body (or it is empty).
    public static func canonical(method: String, pathAndQuery: String, timestamp: Int, body: Data?) -> String {
        let bodyHash = body.flatMap { $0.isEmpty ? nil : HexEncoding.lowercase(SHA256.hash(data: $0)) } ?? ""
        let upperMethod = needsUppercase(method) ? method.uppercased() : method
        return "\(upperMethod)\n\(pathAndQuery)\n\(timestamp)\n\(bodyHash)"
    }

    /// The URL's percent-encoded path (`/` when empty) and `?query` when it has one.
    public static func pathAndQuery(of url: URL) -> String {
        if url.baseURL == nil, let fast = fastPathAndQuery(url.absoluteString) {
            return fast
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        var path = components?.percentEncodedPath ?? url.path
        if path.isEmpty { path = "/" }
        guard let query = components?.percentEncodedQuery else { return path }
        return path + "?" + query
    }

    private static func needsUppercase(_ s: String) -> Bool {
        for b in s.utf8 where (b >= 0x61 && b <= 0x7A) || b >= 0x80 { return true }
        return false
    }

    /// Extracts percent-encoded path (`/` when empty) + optional `?query` directly from ASCII `scheme://authority...`.
    private static func fastPathAndQuery(_ absolute: String) -> String? {
        var copy = absolute
        return copy.withUTF8 { buf in
            let n = buf.count
            guard n >= 4 else { return nil }
            let first = buf[0]
            guard (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) else { return nil }
            var schemeEnd = 1
            while schemeEnd < n {
                let c = buf[schemeEnd]
                if c == 0x3A { break }
                let ok = (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
                    || (c >= 0x30 && c <= 0x39) || c == 0x2B || c == 0x2D || c == 0x2E
                guard ok else { return nil }
                schemeEnd += 1
            }
            guard schemeEnd + 3 <= n, buf[schemeEnd] == 0x3A, buf[schemeEnd + 1] == 0x2F, buf[schemeEnd + 2] == 0x2F else { return nil }
            var authEnd = schemeEnd + 3
            while authEnd < n {
                let c = buf[authEnd]
                if c == 0x2F || c == 0x3F || c == 0x23 { break }
                if c < 0x21 || c >= 0x7F { return nil }
                authEnd += 1
            }
            var end = authEnd
            while end < n {
                let c = buf[end]
                if c == 0x23 { break } // "#"
                if c < 0x21 || c >= 0x7F { return nil }
                end += 1
            }
            if authEnd == end { return "/" }
            if buf[authEnd] == 0x3F {
                // Empty path with "?query" -> "/?query"
                let sliceLen = end - authEnd
                return String(unsafeUninitializedCapacity: sliceLen + 1) { dst in
                    dst[0] = 0x2F
                    for i in 0..<sliceLen { dst[i + 1] = buf[authEnd + i] }
                    return sliceLen + 1
                }
            }
            return String(decoding: buf[authEnd..<end], as: UTF8.self)
        }
    }

    /// The three device headers for one request, signed now.
    public func headers(method: String, pathAndQuery: String, body: Data?) throws -> [String: String] {
        let timestamp = Int(now().timeIntervalSince1970)
        let signature = try identity.sign(canonical: Self.canonical(method: method, pathAndQuery: pathAndQuery,
                                                                     timestamp: timestamp, body: body))
        return [Self.idHeader: identity.id, Self.timestampHeader: String(timestamp), Self.signatureHeader: signature]
    }

    /// Sets the device headers on `request` for its method, URL and body.
    public func sign(_ request: inout URLRequest) throws {
        guard let url = request.url else { return }
        let headers = try headers(method: request.httpMethod ?? "GET", pathAndQuery: Self.pathAndQuery(of: url),
                                  body: request.httpBody)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    }
}

enum DeviceHubISO8601 {
    private static let fracStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let wholeStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    static func parse(_ text: String) -> Date? {
        if let fast = fastParse(text) { return fast }
        return (try? fracStyle.parse(text)) ?? (try? wholeStyle.parse(text))
    }

    /// Direct UTF-8 RFC 3339 parser (`YYYY-MM-DDTHH:MM:SS[.frac](Z|±HH[:]MM)`) matching `ISO8601FormatStyle` bit-for-bit.
    private static func fastParse(_ text: String) -> Date? {
        var copy = text
        return copy.withUTF8 { b in
            let n = b.count
            guard n >= 20, b[4] == 45, b[7] == 45, b[10] == 84, b[13] == 58, b[16] == 58 else { return nil }
            func d2(_ i: Int) -> Int? {
                let hi = Int(b[i]) - 48, lo = Int(b[i + 1]) - 48
                return (hi >= 0 && hi <= 9 && lo >= 0 && lo <= 9) ? hi * 10 + lo : nil
            }
            guard let y1 = d2(0), let y2 = d2(2), let mo = d2(5), let da = d2(8),
                  let hr = d2(11), let mi = d2(14), let se = d2(17) else { return nil }
            let yr = y1 * 100 + y2
            guard (1...12).contains(mo), (0...23).contains(hr), (0...59).contains(mi), (0...59).contains(se) else { return nil }
            let leap = (yr % 4 == 0 && yr % 100 != 0) || (yr % 400 == 0)
            let maxD = mo == 2 ? (leap ? 29 : 28) : ((mo == 4 || mo == 6 || mo == 9 || mo == 11) ? 30 : 31)
            guard (1...maxD).contains(da) else { return nil }
            var i = 19, frac = 0.0
            if i < n && b[i] == 46 {
                i += 1
                var val: UInt64 = 0, scale = 1.0, digits = 0
                while i < n && b[i] >= 48 && b[i] <= 57 {
                    if digits < 9 { val = val * 10 + UInt64(b[i] - 48); scale *= 10.0 }
                    digits += 1; i += 1
                }
                guard digits > 0 else { return nil }
                frac = Double(val) / scale
            }
            guard i < n else { return nil }
            var tz = 0
            if b[i] == 90 { guard i + 1 == n else { return nil } }
            else if b[i] == 43 || b[i] == 45 {
                let sign = b[i] == 43 ? 1 : -1; i += 1
                guard i + 2 <= n, let tzh = d2(i) else { return nil }; i += 2
                if i < n && b[i] == 58 { i += 1 }
                guard i + 2 == n, let tzm = d2(i), tzh <= 23, tzm <= 59 else { return nil }
                tz = sign * (tzh * 3600 + tzm * 60)
            } else { return nil }
            let y = yr - (mo <= 2 ? 1 : 0)
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + da - 1
            let days = Int64(era) * 146097 + Int64(yoe * 365 + yoe / 4 - yoe / 100 + doy) - 719468
            let secs = days * 86400 + Int64(hr * 3600 + mi * 60 + se - tz)
            return Date(timeIntervalSinceReferenceDate: Double(secs - 978_307_200) + frac)
        }
    }
}
