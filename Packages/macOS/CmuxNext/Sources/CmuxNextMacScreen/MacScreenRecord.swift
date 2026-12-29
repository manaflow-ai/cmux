public import CmuxNextDevices
public import Foundation

/// What a Mac Screen page tab shows: the home page or one of the user's
/// devices from the device hub. Its address, `cmux://mac-screen` or
/// `cmux://mac-screen?device=<device id>`, typed in a browser's address bar,
/// opens the page tab. An old `?mac=<id>` record (link pairing, which is
/// gone) still parses, so a restored tab can say links are no longer
/// supported. The record holds only ids, because routes persist and travel
/// with the tree.
///
/// A run's screen link (`acpmux share-host link`) adds `display=<CGDirectDisplayID>`
/// (decimal), optional `control=1` (Full Control; absent is View Only) and
/// `name=<run name>` (a label, never used for routing). Its web form,
/// `https://cmux.com/deeplink/screen?device=&display=`, names the same record
/// (``init(link:linkScheme:)``).
public nonisolated struct MacScreenRecord: Sendable, Hashable {
    public static let scheme = "cmux"
    public static let urlHost = "mac-screen"
    /// The hosts and path of a screen link's web form.
    public static let webHosts: Set<String> = ["cmux.com", "www.cmux.com"]
    public static let webPath = "/deeplink/screen"
    /// The home page.
    public static let homeURL = MacScreenRecord(macID: nil).url

    /// An old link-pairing record's id (no longer supported); nil otherwise.
    public var macID: UUID?
    /// The device hub device this tab shows (its lowercase id); nil otherwise.
    public var deviceID: String?
    /// The device's display a run's link names (a CGDirectDisplayID); nil: the host's default.
    public var display: UInt32?
    /// The link asked for Full Control (`control=1`); otherwise it opens View Only.
    public var control = false
    /// The run's name from its link (shown beside the device's name; never trusted for routing).
    public var name: String?
    /// This Mac's own window, shown alone (the app pane, ``MacScreenLocalHost``): no device, no hub.
    /// Its address is `cmux://mac-screen?local=1&window=<CGWindowID>`.
    public var local = false
    /// The window shown alone (a CGWindowID): This Mac's, or a device's (`app-pane open --device --window`).
    public var window: UInt32?

    public init(macID: UUID?) {
        self.macID = macID
        deviceID = nil
    }

    /// One of the user's devices (the device hub's id).
    public init(deviceID: String, display: UInt32? = nil, control: Bool = false, name: String? = nil) {
        macID = nil
        self.deviceID = Self.normalizedDeviceID(deviceID)
        guard self.deviceID != nil else { return }
        self.display = display
        self.control = control
        self.name = Self.normalizedName(name)
    }

    /// One of This Mac's windows in an app pane (Leo, 2026-12-14: "im just saying we could try embedding apps").
    public init(thisMacWindow window: UInt32?) {
        macID = nil
        deviceID = nil
        local = true
        self.window = window
    }

    /// A run's screen link: it names a display. Its tab connects on its own (View Only unless `control`).
    public var isRunLink: Bool { deviceID != nil && display != nil }

    /// The session scope the link asks for.
    public var scope: SessionScope { control ? .full : .view }

    /// The home page: neither a Mac nor a device.
    public var isHome: Bool { macID == nil && deviceID == nil && !local }

    /// The record at `url`; nil for any other address. An unknown or malformed
    /// `mac` or `device` opens the home page; `device` wins over `mac`.
    public init?(url: URL) {
        guard Self.matches(url) else { return nil }
        self.init(parsedQuery: Self.parseQuery(from: url))
    }

    /// A screen link opened from anywhere: `cmux://mac-screen…` (or this
    /// build's `linkScheme`), or the web form
    /// `https://cmux.com/deeplink/screen?device=&display=`. A web link with no
    /// valid device opens the home page. Nil for any other URL.
    public init?(link url: URL, linkScheme: String? = nil) {
        if let linkScheme, !Self.asciiEqualsLower(linkScheme, Self.schemeBytes),
           let urlScheme = url.scheme, Self.asciiEqualsCaseInsensitive(urlScheme, linkScheme),
           let host = url.host, Self.asciiEqualsLower(host, Self.hostBytes) {
            self.init(parsedQuery: Self.parseQuery(from: url))
            return
        }
        if Self.matches(url) {
            self.init(parsedQuery: Self.parseQuery(from: url))
            return
        }
        guard Self.isWebLink(url) else { return nil }
        let query = Self.parseQuery(from: url)
        guard let device = query.device.flatMap(Self.normalizedDeviceID) else {
            self.init(macID: nil)
            return
        }
        self.init(device: device, query: query)
    }

    /// `https://cmux.com/deeplink/screen` (or www.cmux.com), any query.
    public static func isWebLink(_ url: URL?) -> Bool {
        guard let url, let s = url.scheme, asciiEqualsLower(s, httpsBytes), let host = url.host,
              asciiEqualsLower(host, cmuxHostBytes) || asciiEqualsLower(host, wwwCmuxHostBytes)
        else { return false }
        let path = url.path
        let utf8 = path.utf8
        var end = utf8.endIndex
        let start = utf8.startIndex
        while end > start {
            let prev = utf8.index(before: end)
            if prev > start, utf8[prev] == 0x2F { end = prev } else { break }
        }
        return utf8[start..<end].elementsEqual(webPathBytes)
    }

    private struct ParsedQuery {
        var local, window, device, display, control, mac, name: String?
    }

    private init(parsedQuery query: ParsedQuery) {
        if query.local == "1" {
            self.init(thisMacWindow: query.window.flatMap(Self.displayID))
            return
        }
        if let device = query.device.flatMap(Self.normalizedDeviceID) {
            self.init(device: device, query: query)
            return
        }
        self.init(macID: query.mac.flatMap(UUID.init(uuidString:)))
    }

    /// A device record with a link's display, control and name.
    private init(device: String, query: ParsedQuery) {
        self.init(deviceID: device, display: query.display.flatMap(Self.displayID),
                  control: query.control == "1", name: query.name)
        window = query.window.flatMap(Self.displayID)
    }

    public var url: URL {
        var out: [UInt8] = []
        out.reserveCapacity(96)
        out.append(contentsOf: Self.baseURLBytes)
        if local {
            out.append(contentsOf: "?local=1".utf8)
            if let window { out.append(contentsOf: "&window=".utf8); Self.appendDecimal(window, to: &out) }
        } else if let deviceID {
            out.append(contentsOf: "?device=".utf8)
            out.append(contentsOf: deviceID.utf8)
            if let window { out.append(contentsOf: "&window=".utf8); Self.appendDecimal(window, to: &out) }
            if let display { out.append(contentsOf: "&display=".utf8); Self.appendDecimal(display, to: &out) }
            if control { out.append(contentsOf: "&control=1".utf8) }
            // A run's name may hold `&`, `=` or `+`: encoded so it stays one value.
            if let name { out.append(contentsOf: "&name=".utf8); Self.appendPercentEncodedValue(name, to: &out) }
        } else if let macID {
            out.append(contentsOf: "?mac=".utf8)
            out.append(contentsOf: macID.uuidString.utf8)
        }
        // A scheme, a host and query items always form a URL; /dev/null only stands in for the type checker.
        return URL(string: String(decoding: out, as: UTF8.self)) ?? URL(fileURLWithPath: "/dev/null")
    }

    public static func matches(_ url: URL?) -> Bool {
        guard let url, let s = url.scheme, let h = url.host else { return false }
        return asciiEqualsLower(s, schemeBytes) && asciiEqualsLower(h, hostBytes)
    }

    /// What a query value keeps unencoded: the query's characters but the ones that split or change it.
    private static let valueAllowedTable: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 128)
        for byte in "!$'()*,-./0123456789:;?@ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz~".utf8 { table[Int(byte)] = 1 }
        return table
    }()

    private static let upperHex: [UInt8] = Array("0123456789ABCDEF".utf8)
    private static let schemeBytes: [UInt8] = Array("cmux".utf8)
    private static let hostBytes: [UInt8] = Array("mac-screen".utf8)
    private static let httpsBytes: [UInt8] = Array("https".utf8)
    private static let cmuxHostBytes: [UInt8] = Array("cmux.com".utf8)
    private static let wwwCmuxHostBytes: [UInt8] = Array("www.cmux.com".utf8)
    private static let webPathBytes: [UInt8] = Array("/deeplink/screen".utf8)
    private static let baseURLBytes: [UInt8] = Array("cmux://mac-screen".utf8)

    private static func appendDecimal(_ value: UInt32, to out: inout [UInt8]) {
        var v = value
        var buf: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var n = 0
        withUnsafeMutableBytes(of: &buf) { ptr in
            for _ in 0..<10 { ptr[n] = 0x30 &+ UInt8(v % 10); v /= 10; n += 1; if v == 0 { break } }
            while n > 0 { n -= 1; out.append(ptr[n]) }
        }
    }

    private static func appendPercentEncodedValue(_ value: String, to out: inout [UInt8]) {
        for byte in value.utf8 {
            if byte < 128, valueAllowedTable[Int(byte)] != 0 { out.append(byte) }
            else { out.append(0x25); out.append(upperHex[Int(byte >> 4)]); out.append(upperHex[Int(byte & 0x0F)]) }
        }
    }

    private static func asciiEqualsLower(_ text: String, _ lower: [UInt8]) -> Bool {
        let utf8 = text.utf8
        guard utf8.count == lower.count else { return false }
        var idx = utf8.startIndex
        for target in lower {
            let b = utf8[idx]
            if ((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b) != target { return false }
            idx = utf8.index(after: idx)
        }
        return true
    }

    private static func asciiEqualsCaseInsensitive(_ a: String, _ b: String) -> Bool {
        let ua = a.utf8, ub = b.utf8
        guard ua.count == ub.count else { return false }
        var ia = ua.startIndex, ib = ub.startIndex
        while ia < ua.endIndex {
            let ba = ua[ia], bb = ub[ib]
            if ba >= 0x80 || bb >= 0x80 { return a.lowercased() == b.lowercased() }
            if ((ba >= 0x41 && ba <= 0x5A) ? (ba | 0x20) : ba) != ((bb >= 0x41 && bb <= 0x5A) ? (bb | 0x20) : bb) { return false }
            ia = ua.index(after: ia); ib = ub.index(after: ib)
        }
        return true
    }

    private static func parseQuery(from url: URL) -> ParsedQuery {
        guard url.baseURL == nil else { return parseQueryFallback(from: url) }
        let raw = url.absoluteString
        let utf8 = raw.utf8
        guard let qIdx = utf8.firstIndex(of: 0x3F) else { return ParsedQuery() }
        let start = utf8.index(after: qIdx)
        let end = utf8[start...].firstIndex(of: 0x23) ?? utf8.endIndex
        guard start < end else { return ParsedQuery() }
        var result = ParsedQuery()
        var seen: UInt8 = 0
        var cur = start
        while cur <= end {
            let amp = utf8[cur..<end].firstIndex(of: 0x26) ?? end
            if cur < amp {
                let eq = utf8[cur..<amp].firstIndex(of: 0x3D)
                let keySlice = eq.map { utf8[cur..<$0] } ?? utf8[cur..<amp]
                let valSlice: Substring.UTF8View? = eq.map { utf8[utf8.index(after: $0)..<amp] }
                let decodedKey: [UInt8]?
                if keySlice.contains(0x25) {
                    guard let d = percentDecode(keySlice) else { return parseQueryFallback(from: url) }
                    decodedKey = d
                } else { decodedKey = nil }
                @inline(__always) func keyIs(_ target: StaticString) -> Bool {
                    target.withUTF8Buffer { tb in decodedKey.map { $0.elementsEqual(tb) } ?? keySlice.elementsEqual(tb) }
                }
                @inline(__always) func assign(_ bit: UInt8, _ field: inout String?) -> Bool {
                    guard seen & bit == 0 else { return true }
                    seen |= bit
                    guard let vs = valSlice else { field = nil; return true }
                    if !vs.contains(0x25) { field = String(decoding: vs, as: UTF8.self); return true }
                    guard let d = percentDecode(vs) else { return false }
                    field = String(decoding: d, as: UTF8.self)
                    return true
                }
                let ok: Bool
                if keyIs("local") { ok = assign(1, &result.local) }
                else if keyIs("window") { ok = assign(2, &result.window) }
                else if keyIs("device") { ok = assign(4, &result.device) }
                else if keyIs("display") { ok = assign(8, &result.display) }
                else if keyIs("control") { ok = assign(16, &result.control) }
                else if keyIs("mac") { ok = assign(32, &result.mac) }
                else if keyIs("name") { ok = assign(64, &result.name) }
                else { ok = true }
                guard ok else { return parseQueryFallback(from: url) }
            }
            if amp == end { break }
            cur = utf8.index(after: amp)
        }
        return result
    }

    private static func parseQueryFallback(from url: URL) -> ParsedQuery {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var r = ParsedQuery()
        var seen: UInt8 = 0
        for item in items {
            switch item.name {
            case "local" where seen & 1 == 0: seen |= 1; r.local = item.value
            case "window" where seen & 2 == 0: seen |= 2; r.window = item.value
            case "device" where seen & 4 == 0: seen |= 4; r.device = item.value
            case "display" where seen & 8 == 0: seen |= 8; r.display = item.value
            case "control" where seen & 16 == 0: seen |= 16; r.control = item.value
            case "mac" where seen & 32 == 0: seen |= 32; r.mac = item.value
            case "name" where seen & 64 == 0: seen |= 64; r.name = item.value
            default: break
            }
        }
        return r
    }

    private static func percentDecode(_ slice: Substring.UTF8View) -> [UInt8]? {
        @inline(__always) func hex(_ b: UInt8) -> UInt8? {
            if b >= 0x30 && b <= 0x39 { return b &- 0x30 }
            if b >= 0x41 && b <= 0x46 { return b &- 0x37 }
            if b >= 0x61 && b <= 0x66 { return b &- 0x57 }
            return nil
        }
        var out: [UInt8] = []
        out.reserveCapacity(slice.count)
        var idx = slice.startIndex
        let end = slice.endIndex
        while idx < end {
            let b = slice[idx]
            if b == 0x25 {
                let i1 = slice.index(after: idx)
                guard i1 < end else { return nil }
                let i2 = slice.index(after: i1)
                guard i2 < end, let hi = hex(slice[i1]), let lo = hex(slice[i2]) else { return nil }
                out.append((hi << 4) | lo)
                idx = slice.index(after: i2)
            } else {
                out.append(b)
                idx = slice.index(after: idx)
            }
        }
        return String(bytes: out, encoding: .utf8) != nil ? out : nil
    }

    /// A device id as the hub writes it (a lowercase UUID); nil for anything else.
    static func normalizedDeviceID(_ text: String) -> String? {
        let utf8 = text.utf8
        var start = utf8.startIndex, end = utf8.endIndex
        while start < end, utf8[start] == 0x20 || utf8[start] == 0x09 { start = utf8.index(after: start) }
        while end > start {
            let prev = utf8.index(before: end)
            if utf8[prev] == 0x20 || utf8[prev] == 0x09 { end = prev } else { break }
        }
        if start < end, utf8[start] >= 0x80 || utf8[utf8.index(before: end)] >= 0x80 {
            return UUID(uuidString: text.trimmingCharacters(in: .whitespaces)).map { $0.uuidString.lowercased() }
        }
        let slice = utf8[start..<end]
        guard slice.count == 36 else { return nil }
        var out = [UInt8](repeating: 0, count: 36)
        var pos = 0
        for b in slice {
            if pos == 8 || pos == 13 || pos == 18 || pos == 23 {
                guard b == 0x2D else { return nil }
                out[pos] = 0x2D
            } else if (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) { out[pos] = b }
            else if b >= 0x41 && b <= 0x46 { out[pos] = b | 0x20 }
            else { return nil }
            pos += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// A CGDirectDisplayID as a link writes it (decimal, nonzero); nil for anything else.
    static func displayID(_ text: String) -> UInt32? {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return nil }
        var value: UInt64 = 0
        for b in utf8 {
            guard b >= 0x30 && b <= 0x39 else { return nil }
            value = value &* 10 &+ UInt64(b &- 0x30)
            if value > UInt64(UInt32.max) { return nil }
        }
        return value == 0 ? nil : UInt32(value)
    }

    /// A run's name as a label: trimmed, one line, at most 80 characters; nil when empty.
    static func normalizedName(_ text: String?) -> String? {
        guard let text else { return nil }
        for b in text.utf8 where b >= 0x80 {
            let line = text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return line.isEmpty ? nil : String(line.prefix(80))
        }
        let utf8 = text.utf8
        var start = utf8.startIndex, end = utf8.endIndex
        @inline(__always) func isTrimmed(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
        while start < end, isTrimmed(utf8[start]) { start = utf8.index(after: start) }
        while end > start {
            let prev = utf8.index(before: end)
            if isTrimmed(utf8[prev]) { end = prev } else { break }
        }
        guard start < end else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(min(80, utf8.distance(from: start, to: end)))
        var idx = start
        while idx < end, out.count < 80 {
            let b = utf8[idx]
            out.append((b >= 0x0A && b <= 0x0D) ? 0x20 : b)
            idx = utf8.index(after: idx)
        }
        return String(decoding: out, as: UTF8.self)
    }
}
