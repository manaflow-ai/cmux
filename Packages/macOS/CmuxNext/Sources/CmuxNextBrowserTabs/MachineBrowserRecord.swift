public import Foundation

/// The record of a browser tab whose page runs on another machine (cx-2cob,
/// Lawrence 2026-10-09: a browser in a machine's workspace runs on that
/// machine): `cmux://remote-browser?machine=<id>[&url=<first page>]`. It
/// names the machine, never an address or a secret; cmux finds the
/// machine's browser host over its own authenticated link (slice 2). The
/// development loopback record (`?address=`) is a different record.
public nonisolated struct MachineBrowserRecord: Hashable, Sendable {
    public static let scheme = "cmux"
    public static let urlHost = "remote-browser"

    public let machine: String
    /// The page to open first (http or https only).
    public let initialURL: URL?

    public init(machine: String, initialURL: URL?) {
        self.machine = machine
        self.initialURL = initialURL.flatMap(Self.webPage)
    }

    public init?(url: URL) {
        if url.baseURL == nil {
            switch Self.fastParse(url.absoluteString, extractURL: true) {
            case let .matched(machine, initialURL):
                self.init(machine: machine, initialURL: initialURL)
                return
            case .noMatch:
                return nil
            case .fallback:
                break
            }
        }
        guard Self.matchesSchemeHost(url),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              !items.contains(where: { $0.name == "address" }),
              let machine = items.first(where: { $0.name == "machine" })?.value, !machine.isEmpty else { return nil }
        self.init(machine: machine, initialURL: items.first { $0.name == "url" }?.value.flatMap(URL.init(string:)))
    }

    public static func matches(_ url: URL?) -> Bool {
        guard let url else { return false }
        if url.baseURL == nil {
            switch fastParse(url.absoluteString, extractURL: false) {
            case .matched: return true
            case .noMatch: return false
            case .fallback: break
            }
        }
        return Self(url: url) != nil
    }

    /// The record in `text` (a tab's record URL) when it names `machine`,
    /// the machine whose tree holds the tab. A machine's tree can never make
    /// this Mac open a browser on another machine.
    public static func owned(_ text: String?, byMachine machine: String) -> MachineBrowserRecord? {
        guard let record = text.flatMap(URL.init(string:)).flatMap(Self.init(url:)), record.machine == machine else { return nil }
        return record
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.urlHost
        components.queryItems = [URLQueryItem(name: "machine", value: machine)]
            + (initialURL.map { [URLQueryItem(name: "url", value: $0.absoluteString)] } ?? [])
        return components.url ?? URL(fileURLWithPath: "/")
    }

    private enum FastParseResult {
        case matched(machine: String, initialURL: URL?)
        case noMatch
        case fallback
    }

    /// Direct UTF-8 prefix + single-pass query scanner avoiding `URLComponents` allocation.
    private static func fastParse(_ absolute: String, extractURL: Bool) -> FastParseResult {
        var copy = absolute
        return copy.withUTF8 { buf in
            // Prefix: "cmux://remote-browser" (21 bytes, case-insensitive ASCII)
            let prefixLen = 21
            guard buf.count > prefixLen else { return .noMatch }
            let prefixOk = ("cmux://remote-browser" as StaticString).withUTF8Buffer { pbuf in
                for i in 0..<prefixLen {
                    let b = buf[i]
                    let bl = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if bl != pbuf[i] { return false }
                }
                return true
            }
            guard prefixOk else { return .noMatch }
            let afterHost = buf[prefixLen]
            if afterHost != 0x3F && afterHost != 0x2F { return .fallback }
            var qStart = -1
            var qEnd = buf.count
            var i = prefixLen
            while i < buf.count {
                let c = buf[i]
                if c == 0x23 { qEnd = i; break }
                if c == 0x3F && qStart == -1 { qStart = i + 1 }
                i += 1
            }
            guard qStart != -1 else { return .noMatch }
            var machineValue: String?
            var urlValue: String?
            var pos = qStart
            while pos <= qEnd {
                var itemEnd = pos
                var eqIdx = -1
                while itemEnd < qEnd {
                    let c = buf[itemEnd]
                    if c == 0x26 { break }
                    if c == 0x3D && eqIdx == -1 { eqIdx = itemEnd }
                    itemEnd += 1
                }
                if itemEnd > pos {
                    let nameEnd = eqIdx == -1 ? itemEnd : eqIdx
                    for k in pos..<nameEnd where buf[k] == 0x25 || buf[k] >= 0x80 { return .fallback }
                    let nameLen = nameEnd - pos
                    if nameLen == 7 && equalsBytes(buf, start: pos, "address") {
                        return .noMatch
                    }
                    if eqIdx != -1 {
                        if machineValue == nil && nameLen == 7 && equalsBytes(buf, start: pos, "machine") {
                            guard let decoded = decodeQueryValue(buf, start: eqIdx + 1, end: itemEnd) else { return .fallback }
                            machineValue = decoded
                        } else if extractURL && urlValue == nil && nameLen == 3 && equalsBytes(buf, start: pos, "url") {
                            guard let decoded = decodeQueryValue(buf, start: eqIdx + 1, end: itemEnd) else { return .fallback }
                            urlValue = decoded
                        }
                    }
                }
                if itemEnd == qEnd { break }
                pos = itemEnd + 1
            }
            guard let machineValue, !machineValue.isEmpty else { return .noMatch }
            return .matched(machine: machineValue, initialURL: extractURL ? urlValue.flatMap(URL.init(string:)) : nil)
        }
    }

    private static func decodeQueryValue(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> String? {
        var hasPercent = false
        for i in start..<end where buf[i] == 0x25 { hasPercent = true; break }
        let raw = String(decoding: buf[start..<end], as: UTF8.self)
        return hasPercent ? raw.removingPercentEncoding : raw
    }

    private static func equalsBytes(_ buf: UnsafeBufferPointer<UInt8>, start: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { lbuf in
            for i in 0..<lbuf.count where buf[start + i] != lbuf[i] { return false }
            return true
        }
    }

    private static func matchesSchemeHost(_ url: URL) -> Bool {
        url.scheme?.lowercased() == Self.scheme && url.host()?.lowercased() == Self.urlHost
    }

    private static func webPage(_ url: URL) -> URL? {
        guard var scheme = url.scheme else { return nil }
        let ok = scheme.withUTF8 { buf in
            let n = buf.count
            guard n == 4 || n == 5 else { return false }
            guard (buf[0] | 0x20) == 0x68, (buf[1] | 0x20) == 0x74,
                  (buf[2] | 0x20) == 0x74, (buf[3] | 0x20) == 0x70 else { return false }
            return n == 4 || (buf[4] | 0x20) == 0x73
        }
        return ok ? url : nil
    }
}
