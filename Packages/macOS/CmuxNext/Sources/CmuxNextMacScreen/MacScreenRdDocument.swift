import CmuxScreenKit
import CoreGraphics
import Foundation

/// The offer (viewer) and answer (host) of a Mac Screen session on cmux.rd/1
/// (plans/cmux-next/remote-desktop-mac-host.md section 7). They travel in the
/// device hub session's signaling as the offer's and answer's text, which the
/// Session DO forwards unread; `TicketSignaling` signs every `a=fingerprint:`
/// line with this device's key and checks the peer's against the key its
/// ticket names. The fingerprint line carries this side's cmux.rd session key,
/// so a session key is only ever accepted from the device the hub admitted.
/// The other lines are routes and wishes; the link authenticates every packet.
///
///     cmux.rd/1
///     a=fingerprint:cmux-rd-key <64 hex>
///     a=cmux-rd-candidate:host 192.168.1.4:51000     (repeated)
///     a=cmux-rd-display:1                             (offer: the display to show)
///     a=cmux-rd-display-id:69734208                   (offer: a run's display by CGDirectDisplayID; wins over the index)
///     a=cmux-rd-max-width:1920                        (offer: the quality wish)
///     a=cmux-rd-max-fps:120                           (offer)
///     a=cmux-rd-max-kbps:5000                         (offer: Customize's bitrate cap)
///     a=cmux-rd-cursor:0                              (offer: Customize's cursor; 1 or absent shows it)
///     a=cmux-rd-encode-profile:ultra                  (offer: remote.screenSharingProfile; absent: standard)
///     a=cmux-rd-displays:3342x2160,1920x1080          (answer: the host's displays)
///     a=cmux-rd-display-ids:1,69734208                (answer: the displays' CGDirectDisplayIDs, same order)
///     a=cmux-rd-current:0                             (answer: the display it streams)
///     a=cmux-rd-window:4242                           (offer: one window instead of a display, the app pane)
nonisolated struct MacScreenRdDocument: Equatable, Sendable {
    static let header = "cmux.rd/1"
    static let keyPrefix = "cmux-rd-key "

    /// This side's session key (64 hex).
    var key: String
    var candidates: [String] = []
    var display: Int?
    /// The display to show by CGDirectDisplayID (a run's screen link); the host shows the main display when it is gone.
    var displayID: UInt32?
    var maxWidth: Int?
    var maxFps: Int?
    var maxKbps: Int?
    var cursor: Bool?
    /// The encode profile the viewer asks for (`ultra`); nil asks for the host's standard one.
    var encodeProfile: String?
    var displays: [CGSize] = []
    /// The host's displays' CGDirectDisplayIDs, in `displays` order (empty from an older host).
    var displayIDs: [UInt32] = []
    var currentDisplay: Int?
    /// The window to show instead of a display (a CGWindowID): the app pane. The host streams it alone and drives its
    /// app in the background (cmux-rd-host `mac/input.rs`). A host that predates it shows the display.
    var window: UInt32?
    /// Answer: the windows the viewer may show one of (`a=cmux-rd-window-offer:ID WxH TITLE`, the title percent-encoded),
    /// for the app pane. Empty from an older host.
    var windows: [Window] = []

    /// One window the host offers: its CGWindowID, its size in pixels and its title.
    struct Window: Equatable, Sendable {
        var id: UInt32
        var size: CGSize
        var title: String

        /// `ID WxH TITLE` (cmux-rd-proto `DocWindow`); nil when malformed.
        init?(line: String) { self.init(utf8: line.utf8[line.utf8.startIndex..<line.utf8.endIndex]) }

        init?(utf8: Substring.UTF8View) {
            guard let sp1 = utf8.firstIndex(of: 0x20),
                  let id = MacScreenRdDocument.parseUInt32(utf8[utf8.startIndex..<sp1]) else { return nil }
            let afterSp1 = utf8.index(after: sp1)
            let sp2 = utf8[afterSp1...].firstIndex(of: 0x20)
            guard let size = MacScreenRdDocument.parseSize(sp2.map { utf8[afterSp1..<$0] } ?? utf8[afterSp1...]) else { return nil }
            let title: String
            if let sp2 {
                let rawSlice = utf8[utf8.index(after: sp2)...]
                if rawSlice.contains(0x25) {
                    guard let decoded = String(decoding: rawSlice, as: UTF8.self).removingPercentEncoding else { return nil }
                    title = decoded
                } else { title = String(decoding: rawSlice, as: UTF8.self) }
            } else { title = "" }
            self.init(id: id, size: size, title: title)
        }

        init(id: UInt32, size: CGSize, title: String) { self.id = id; self.size = size; self.title = title }

        private static let titleAllowed: [UInt8] = {
            var table = [UInt8](repeating: 0, count: 128)
            for byte in " !$&'()*+,-./0123456789:;=?@ABCDEFGHIJKLMNOPQRSTUVWXYZ_abcdefghijklmnopqrstuvwxyz~".utf8 { table[Int(byte)] = 1 }
            return table
        }()
        private static let upperHex: [UInt8] = Array("0123456789ABCDEF".utf8)

        func appendLine(to out: inout [UInt8]) {
            MacScreenRdDocument.appendUInt(UInt64(id), to: &out); out.append(0x20)
            MacScreenRdDocument.appendInt(Int(size.width), to: &out); out.append(0x78)
            MacScreenRdDocument.appendInt(Int(size.height), to: &out); out.append(0x20)
            for byte in title.utf8 {
                if byte < 128, Self.titleAllowed[Int(byte)] != 0 { out.append(byte) }
                else { out.append(0x25); out.append(Self.upperHex[Int(byte >> 4)]); out.append(Self.upperHex[Int(byte & 0x0F)]) }
            }
        }

        var line: String {
            var out: [UInt8] = []; out.reserveCapacity(title.utf8.count + 32); appendLine(to: &out)
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// Whether this answer says `id` is gone: it lists its display ids and `id` is not one. An older host lists
    /// none, so it says nothing either way.
    func lacksDisplay(_ id: UInt32) -> Bool { !displayIDs.isEmpty && !displayIDs.contains(id) }

    var text: String {
        var out: [UInt8] = []
        out.reserveCapacity(256 + candidates.count * 48 + windows.count * 48)
        @inline(__always) func crlf() { out.append(0x0D); out.append(0x0A) }
        out.append(contentsOf: "cmux.rd/1\r\na=fingerprint:cmux-rd-key ".utf8); out.append(contentsOf: key.utf8); crlf()
        for c in candidates { out.append(contentsOf: "a=cmux-rd-candidate:".utf8); out.append(contentsOf: c.utf8); crlf() }
        if let display { out.append(contentsOf: "a=cmux-rd-display:".utf8); Self.appendInt(display, to: &out); crlf() }
        if let displayID { out.append(contentsOf: "a=cmux-rd-display-id:".utf8); Self.appendUInt(UInt64(displayID), to: &out); crlf() }
        if let maxWidth { out.append(contentsOf: "a=cmux-rd-max-width:".utf8); Self.appendInt(maxWidth, to: &out); crlf() }
        if let maxFps { out.append(contentsOf: "a=cmux-rd-max-fps:".utf8); Self.appendInt(maxFps, to: &out); crlf() }
        if let maxKbps { out.append(contentsOf: "a=cmux-rd-max-kbps:".utf8); Self.appendInt(maxKbps, to: &out); crlf() }
        if let cursor { out.append(contentsOf: cursor ? "a=cmux-rd-cursor:1\r\n".utf8 : "a=cmux-rd-cursor:0\r\n".utf8) }
        if let encodeProfile { out.append(contentsOf: "a=cmux-rd-encode-profile:".utf8); out.append(contentsOf: encodeProfile.utf8); crlf() }
        if !displays.isEmpty {
            out.append(contentsOf: "a=cmux-rd-displays:".utf8)
            for (i, d) in displays.enumerated() { if i > 0 { out.append(0x2C) }; Self.appendInt(Int(d.width), to: &out); out.append(0x78); Self.appendInt(Int(d.height), to: &out) }
            crlf()
        }
        if !displayIDs.isEmpty {
            out.append(contentsOf: "a=cmux-rd-display-ids:".utf8)
            for (i, id) in displayIDs.enumerated() { if i > 0 { out.append(0x2C) }; Self.appendUInt(UInt64(id), to: &out) }
            crlf()
        }
        if let currentDisplay { out.append(contentsOf: "a=cmux-rd-current:".utf8); Self.appendInt(currentDisplay, to: &out); crlf() }
        if let window { out.append(contentsOf: "a=cmux-rd-window:".utf8); Self.appendUInt(UInt64(window), to: &out); crlf() }
        for w in windows { out.append(contentsOf: "a=cmux-rd-window-offer:".utf8); w.appendLine(to: &out); crlf() }
        return String(decoding: out, as: UTF8.self)
    }

    /// Parses a document; nil when it is not a cmux.rd one or has no valid key.
    init?(text: String) {
        let utf8 = text.utf8
        let end = utf8.endIndex
        var cursor = utf8.startIndex
        var sawHeader = false
        var parsedKey: String?
        while cursor < end {
            while cursor < end, utf8[cursor] == 0x0A || utf8[cursor] == 0x0D { cursor = utf8.index(after: cursor) }
            guard cursor < end else { break }
            var lineEnd = cursor
            while lineEnd < end, utf8[lineEnd] != 0x0A && utf8[lineEnd] != 0x0D { lineEnd = utf8.index(after: lineEnd) }
            var s = cursor, e = lineEnd
            cursor = lineEnd
            while s < e, utf8[s] == 0x20 || utf8[s] == 0x09 { s = utf8.index(after: s) }
            while e > s { let p = utf8.index(before: e); if utf8[p] == 0x20 || utf8[p] == 0x09 { e = p } else { break } }
            let line = utf8[s..<e]
            if !sawHeader { guard line.elementsEqual("cmux.rd/1".utf8) else { return nil }; sawHeader = true; continue }
            guard line.count >= 3, line[s] == 0x61, line[utf8.index(after: s)] == 0x3D else { continue }
            let nameStart = utf8.index(s, offsetBy: 2)
            guard let colon = line[nameStart..<e].firstIndex(of: 0x3A) else { continue }
            let name = line[nameStart..<colon], value = line[utf8.index(after: colon)..<e]
            if name.elementsEqual("fingerprint".utf8) {
                if value.starts(with: "cmux-rd-key ".utf8) { parsedKey = String(decoding: value[value.index(value.startIndex, offsetBy: 12)...], as: UTF8.self) }
            } else if name.elementsEqual("cmux-rd-candidate".utf8) { candidates.append(String(decoding: value, as: UTF8.self)) }
            else if name.elementsEqual("cmux-rd-display".utf8) { display = Self.parseInt(value) }
            else if name.elementsEqual("cmux-rd-display-id".utf8) { displayID = Self.parseUInt32(value) }
            else if name.elementsEqual("cmux-rd-display-ids".utf8) { displayIDs = Self.parseUInt32List(value) }
            else if name.elementsEqual("cmux-rd-max-width".utf8) { maxWidth = Self.parseInt(value) }
            else if name.elementsEqual("cmux-rd-max-fps".utf8) { maxFps = Self.parseInt(value) }
            else if name.elementsEqual("cmux-rd-max-kbps".utf8) { maxKbps = Self.parseInt(value) }
            else if name.elementsEqual("cmux-rd-cursor".utf8) {
                self.cursor = value.count == 1 ? (value[value.startIndex] == 0x31 ? true : value[value.startIndex] == 0x30 ? false : nil) : nil
            } else if name.elementsEqual("cmux-rd-encode-profile".utf8) { encodeProfile = String(decoding: value, as: UTF8.self) }
            else if name.elementsEqual("cmux-rd-current".utf8) { currentDisplay = Self.parseInt(value) }
            else if name.elementsEqual("cmux-rd-window".utf8) { window = Self.parseUInt32(value).flatMap { $0 == 0 ? nil : $0 } }
            else if name.elementsEqual("cmux-rd-window-offer".utf8) { if let offered = Window(utf8: value) { windows.append(offered) } }
            else if name.elementsEqual("cmux-rd-displays".utf8) { displays = Self.parseDisplayList(value) }
        }
        guard sawHeader, let parsedKey, let normalized = Self.normalizeHexKey64(parsedKey) else { return nil }
        self.key = normalized
    }

    init(key: String) { self.key = key }

    /// The Customize wishes of `preferences`: a bitrate cap when one is chosen, and a cursor
    /// line only when it is turned off, so a default offer reads as it always has.
    mutating func customize(_ preferences: ScreenPreferences) {
        maxKbps = preferences.maxKbps
        cursor = preferences.showCursorInStream ? nil : false
    }

    /// The stream size and rate a quality preset asks the host for (nil width: the display's own,
    /// fitted to 3840x2160). `refresh`: the viewer's display rate. `paneWidth`: the pane's screen
    /// area in pixels; Auto streams no wider (a Retina host's full size into a smaller pane costs
    /// capture, encode, network and decode time for pixels nobody sees), and at least 1280 wide.
    /// `maxFps`: Screen Sharing Frame Rate Limit (`remoteDesktop.maxFps`), a cap under the preset's rate.
    static func wish(_ quality: ScreenQuality, refresh: Int, paneWidth: Int? = nil, maxFps: Int? = nil) -> (maxWidth: Int?, maxFps: Int) {
        let refresh = max(1, min(max(30, min(refresh, 120)), maxFps ?? .max))
        return switch quality {
        case .auto: (paneWidth.map { max(1280, ($0 + 15) / 16 * 16) }, refresh)
        case .smooth: (1920, refresh)
        case .low: (1280, min(refresh, 60))
        case .medium: (1920, min(refresh, 60))
        case .high: (nil, min(refresh, 60))
        }
    }

    fileprivate static func appendUInt(_ value: UInt64, to out: inout [UInt8]) {
        var v = value, n = 0
        var buf: (UInt64, UInt64, UInt32) = (0, 0, 0)
        withUnsafeMutableBytes(of: &buf) { ptr in
            for _ in 0..<20 { ptr[n] = 0x30 &+ UInt8(v % 10); v /= 10; n += 1; if v == 0 { break } }
            while n > 0 { n -= 1; out.append(ptr[n]) }
        }
    }

    fileprivate static func appendInt(_ value: Int, to out: inout [UInt8]) {
        if value < 0 { out.append(0x2D); appendUInt(value == Int.min ? UInt64(Int.max) &+ 1 : UInt64(-value), to: &out) }
        else { appendUInt(UInt64(value), to: &out) }
    }

    fileprivate static func parseUInt32(_ slice: Substring.UTF8View) -> UInt32? {
        guard !slice.isEmpty else { return nil }
        var idx = slice.startIndex
        if slice[idx] == 0x2B { idx = slice.index(after: idx); guard idx < slice.endIndex else { return nil } }
        var v: UInt64 = 0
        while idx < slice.endIndex {
            let b = slice[idx]; guard b >= 0x30 && b <= 0x39 else { return nil }
            v = v &* 10 &+ UInt64(b &- 0x30); if v > UInt64(UInt32.max) { return nil }
            idx = slice.index(after: idx)
        }
        return UInt32(v)
    }

    private static func parseInt(_ slice: Substring.UTF8View) -> Int? {
        guard !slice.isEmpty else { return nil }
        var idx = slice.startIndex, negative = false
        if slice[idx] == 0x2D { negative = true; idx = slice.index(after: idx) }
        else if slice[idx] == 0x2B { idx = slice.index(after: idx) }
        guard idx < slice.endIndex else { return nil }
        var v: UInt64 = 0
        let limit: UInt64 = negative ? (UInt64(Int.max) &+ 1) : UInt64(Int.max)
        while idx < slice.endIndex {
            let b = slice[idx]; guard b >= 0x30 && b <= 0x39 else { return nil }
            let d = UInt64(b &- 0x30); if v > (limit &- d) / 10 { return nil }
            v = v &* 10 &+ d; idx = slice.index(after: idx)
        }
        return negative ? (v == UInt64(Int.max) &+ 1 ? Int.min : -Int(v)) : Int(v)
    }

    fileprivate static func parseSize(_ slice: Substring.UTF8View) -> CGSize? {
        var idx = slice.startIndex, first: Double?, second: Double?
        while idx < slice.endIndex {
            while idx < slice.endIndex, slice[idx] == 0x78 { idx = slice.index(after: idx) }
            guard idx < slice.endIndex else { break }
            let s = idx
            while idx < slice.endIndex, slice[idx] != 0x78 { idx = slice.index(after: idx) }
            let tok = slice[s..<idx]
            if let v = parseInt(tok).map(Double.init) ?? Double(String(decoding: tok, as: UTF8.self)) {
                if first == nil { first = v } else if second == nil { second = v } else { return nil }
            }
        }
        guard let w = first, let h = second else { return nil }
        return CGSize(width: w, height: h)
    }

    private static func parseUInt32List(_ slice: Substring.UTF8View) -> [UInt32] {
        var out: [UInt32] = [], idx = slice.startIndex
        while idx < slice.endIndex {
            while idx < slice.endIndex, slice[idx] == 0x2C { idx = slice.index(after: idx) }
            guard idx < slice.endIndex else { break }
            let s = idx; while idx < slice.endIndex, slice[idx] != 0x2C { idx = slice.index(after: idx) }
            if let v = parseUInt32(slice[s..<idx]) { out.append(v) }
        }
        return out
    }

    private static func parseDisplayList(_ slice: Substring.UTF8View) -> [CGSize] {
        var out: [CGSize] = [], idx = slice.startIndex
        while idx < slice.endIndex {
            while idx < slice.endIndex, slice[idx] == 0x2C { idx = slice.index(after: idx) }
            guard idx < slice.endIndex else { break }
            let s = idx; while idx < slice.endIndex, slice[idx] != 0x2C { idx = slice.index(after: idx) }
            if let sz = parseSize(slice[s..<idx]) { out.append(sz) }
        }
        return out
    }

    private static func normalizeHexKey64(_ key: String) -> String? {
        let utf8 = key.utf8
        guard utf8.count == 64 else { return nil }
        var hasUpper = false
        for b in utf8 {
            if (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) { continue }
            guard b >= 0x41 && b <= 0x46 else { return nil }
            hasUpper = true
        }
        guard hasUpper else { return key }
        return String(decoding: utf8.map { ($0 >= 0x41 && $0 <= 0x46) ? ($0 | 0x20) : $0 }, as: UTF8.self)
    }
}

/// The hub's ICE servers as the cmux.rd link takes them: STUN servers for this
/// side's public address, UDP TURN relays (`turn`) for a relayed path when no
/// direct one works, and the TCP and TLS (`turns:`) relays (`turn_stream`), the
/// only way through a network that blocks UDP. Mirrors `rd_doc::servers` in
/// cmux-hub-host: TCP before TLS, the ticket's order within each, and a bare
/// `turns:` host on 5349.
nonisolated struct MacScreenRdServers: Equatable, Sendable {
    /// How a relay is reached: `turn:` over UDP, `turn:..?transport=tcp`, or `turns:` (TLS).
    enum Transport: String, Encodable, Equatable, Sendable { case udp, tcp, tls }

    /// One relay. `transport` is left out for UDP, so a UDP relay reads as it always has.
    struct Turn: Encodable, Equatable, Sendable {
        var addr, username, password: String
        var transport: Transport = .udp
        private enum CodingKeys: String, CodingKey { case addr, username, password, transport }
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(addr, forKey: .addr)
            try container.encode(username, forKey: .username)
            try container.encode(password, forKey: .password)
            if transport != .udp { try container.encode(transport, forKey: .transport) }
        }
    }

    var stun: [String] = []
    /// UDP relays, as every `cmux-rd` reads `turn`.
    var turn: [Turn] = []
    /// TCP relays, then TLS ones, as `cmux-rd` reads `turn_stream`.
    var turnStream: [Turn] = []

    init(_ servers: [ICEServerConfig]) {
        var tcpRelays: [Turn] = [], tlsRelays: [Turn] = []
        for server in servers {
            for url in server.urls {
                let utf8 = url.utf8
                let q = utf8.firstIndex(of: 0x3F)
                let baseEnd = q ?? utf8.endIndex
                let base = utf8[utf8.startIndex..<baseEnd]
                if base.starts(with: "stun:".utf8) {
                    let address = Self.address(base[base.index(base.startIndex, offsetBy: 5)..<baseEnd], defaultPort: ":3478")
                    if !address.isEmpty, !stun.contains(address) { stun.append(address) }
                    continue
                }
                let tls = base.starts(with: "turns:".utf8)
                guard tls || base.starts(with: "turn:".utf8) else { continue }
                let host = base[base.index(base.startIndex, offsetBy: tls ? 6 : 5)..<baseEnd]
                guard !host.isEmpty, let username = server.username, let password = server.credential else { continue }
                var transport: Transport = tls ? .tls : .udp
                if transport == .udp, let q, Self.hasTransportTCP(utf8[utf8.index(after: q)...]) { transport = .tcp }
                let relay = Turn(addr: Self.address(host, defaultPort: transport == .tls ? ":5349" : ":3478"),
                                 username: username, password: password, transport: transport)
                switch transport {
                case .udp: if !turn.contains(relay) { turn.append(relay) }
                case .tcp: if !tcpRelays.contains(relay) { tcpRelays.append(relay) }
                case .tls: if !tlsRelays.contains(relay) { tlsRelays.append(relay) }
                }
            }
        }
        if !tcpRelays.isEmpty || !tlsRelays.isEmpty {
            turnStream.reserveCapacity(tcpRelays.count + tlsRelays.count)
            turnStream.append(contentsOf: tcpRelays); turnStream.append(contentsOf: tlsRelays)
        }
    }

    private static let transportTCPBytes: [UInt8] = Array("transport=tcp".utf8)

    private static func hasTransportTCP(_ query: Substring.UTF8View) -> Bool {
        var idx = query.startIndex
        while idx < query.endIndex {
            while idx < query.endIndex, query[idx] == 0x26 { idx = query.index(after: idx) }
            guard idx < query.endIndex else { break }
            let s = idx; while idx < query.endIndex, query[idx] != 0x26 { idx = query.index(after: idx) }
            let tok = query[s..<idx]
            if tok.count == transportTCPBytes.count {
                var ti = tok.startIndex, match = true
                for target in transportTCPBytes {
                    let b = tok[ti]
                    if ((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b) != target { match = false; break }
                    ti = tok.index(after: ti)
                }
                if match { return true }
            }
        }
        return false
    }

    /// `host` or `host:port` as `host:port` (3478 by default, or 5349 for TLS).
    private static func address(_ text: Substring.UTF8View, defaultPort: String) -> String {
        guard !text.isEmpty else { return "" }
        let host = String(decoding: text, as: UTF8.self)
        return text.contains(0x3A) ? host : host + defaultPort
    }
}
