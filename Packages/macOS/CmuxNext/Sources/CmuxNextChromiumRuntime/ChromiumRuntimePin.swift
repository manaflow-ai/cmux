public import Foundation

/// The Chromium runtime pack an app build was made for, read from the app's
/// `Contents/Resources/cef-runtime.json`.
///
/// The pin sits inside the app's code signature, so its `sha256` is as trusted
/// as the app itself: a downloaded pack is installed only when its bytes hash
/// to it (plans/cmux-next/bundle-size-DESIGN.md section 6.2). Release signing
/// writes the file (`scripts/cmux-next/cef-runtime-pack.sh`); builds that embed
/// Chromium have no pin.
///
/// ```json
/// {"schema": 1, "key": "0123456789abcdef", "cef": "154.0.28",
///  "chromium": "154.0.8037.58", "shim_abi": "…", "sha256": "…",
///  "size": 107000000, "url": "https://files-next.cmux.com/cef-runtime/…",
///  "team_id": "ABCDE12345", "folder": "cmux NIGHTLY Chromium"}
/// ```
public struct ChromiumRuntimePin: Codable, Sendable, Equatable {
    /// The file name of the pin in the app's resources.
    public static let resourceName = "cef-runtime.json"

    /// The pin format; this build reads schema 1.
    public var schema: Int
    /// The pack key: 16 lowercase hex characters, also the install folder name.
    public var key: String
    /// The CEF version in the pack, for diagnostics.
    public var cef: String
    /// The Chromium version in the pack, for diagnostics.
    public var chromium: String
    /// The shim ABI identity. Two packs with the same ABI, folder and team
    /// are interchangeable for one launch (``ChromiumRuntimeStore/select(for:)``).
    public var shimABI: String
    /// The sha256 of the whole pack file, 64 lowercase hex characters.
    public var sha256: String
    /// The size of the pack file in bytes.
    public var size: Int64
    /// Where the pack is downloaded from (https, or http to a loopback host).
    public var url: URL
    /// The Developer ID team that signed the pack's code, nil for ad hoc
    /// (dev) packs, which are checked by hash only.
    public var teamID: String?
    /// The runtime folder's name inside the pack, for example
    /// `cmux NIGHTLY Chromium` (a plain folder, never an `.app`).
    public var folder: String

    enum CodingKeys: String, CodingKey {
        case schema, key, cef, chromium, sha256, size, url, folder
        case shimABI = "shim_abi"
        case teamID = "team_id"
    }

    /// Creates a pin; ``validated()`` checks it.
    public init(schema: Int = 1, key: String, cef: String, chromium: String, shimABI: String, sha256: String,
                size: Int64, url: URL, teamID: String?, folder: String) {
        self.schema = schema
        self.key = key
        self.cef = cef
        self.chromium = chromium
        self.shimABI = shimABI
        self.sha256 = sha256
        self.size = size
        self.url = url
        self.teamID = teamID
        self.folder = folder
    }

    /// Why a pin cannot be used.
    public enum Invalid: Error, Equatable, Sendable {
        case schema(Int)
        case key
        case sha256
        case size
        case url
        case folder
        case teamID
    }

    /// Decodes and validates a pin.
    ///
    /// - Parameter data: The JSON of `cef-runtime.json`.
    /// - Returns: The validated pin.
    /// - Throws: `DecodingError` for malformed JSON, ``Invalid`` for a bad value.
    public static func decode(_ data: Data) throws -> ChromiumRuntimePin {
        if let parsed = decodeFastPath(data) {
            return try parsed.validated()
        }
        return try threadLocalDecoder().decode(ChromiumRuntimePin.self, from: data).validated()
    }

    private static func threadLocalDecoder() -> JSONDecoder {
        let key = "cmux.ChromiumRuntimePin.decoder"
        let dict = Thread.current.threadDictionary
        if let existing = dict[key] as? JSONDecoder { return existing }
        let created = JSONDecoder()
        dict[key] = created
        return created
    }

    /// Single-pass UTF-8 flat JSON parser for `cef-runtime.json`; returns nil to fall back to `JSONDecoder`.
    static func decodeFastPath(_ data: Data) -> ChromiumRuntimePin? {
        data.withUnsafeBytes { raw -> ChromiumRuntimePin? in
            let buf = raw.bindMemory(to: UInt8.self)
            let count = buf.count
            var i = 0
            @inline(__always) func isWS(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
            @inline(__always) func readSimpleString() -> String? {
                guard i < count, buf[i] == 0x22 else { return nil }
                let s = i + 1; var e = s
                while e < count {
                    let c = buf[e]
                    if c == 0x5C || c < 0x20 { return nil }
                    if c == 0x22 { break }
                    e += 1
                }
                guard e < count else { return nil }
                i = e + 1
                return String(decoding: UnsafeBufferPointer(rebasing: buf[s..<e]), as: UTF8.self)
            }
            @inline(__always) func readInt64() -> Int64? {
                guard i < count else { return nil }
                var neg = false
                if buf[i] == 0x2D { neg = true; i += 1; guard i < count else { return nil } }
                let start = i
                if buf[i] == 0x30 {
                    i += 1
                    if i < count && (buf[i] &- 0x30) < 10 { return nil }
                } else {
                    while i < count && (buf[i] &- 0x30) < 10 { i += 1 }
                }
                guard i > start else { return nil }
                if i < count && (buf[i] == 0x2E || buf[i] == 0x65 || buf[i] == 0x45) { return nil }
                var acc: UInt64 = 0
                for p in start..<i {
                    let d = UInt64(buf[p] &- 0x30)
                    let (mul, ov1) = acc.multipliedReportingOverflow(by: 10)
                    let (add, ov2) = mul.addingReportingOverflow(d)
                    if ov1 || ov2 { return nil }
                    acc = add
                }
                if neg {
                    if acc == UInt64(Int64.max) + 1 { return Int64.min }
                    guard acc <= UInt64(Int64.max) else { return nil }
                    return -Int64(acc)
                }
                guard acc <= UInt64(Int64.max) else { return nil }
                return Int64(acc)
            }
            while i < count && isWS(buf[i]) { i += 1 }
            guard i < count, buf[i] == 0x7B else { return nil }
            i += 1; while i < count && isWS(buf[i]) { i += 1 }
            guard i < count, buf[i] != 0x7D else { return nil }
            var schema: Int?; var key: String?; var cef: String?; var chromium: String?
            var shimABI: String?; var sha256: String?; var size: Int64?; var urlStr: String?
            var teamID: String?; var folder: String?
            while i < count {
                guard buf[i] == 0x22 else { return nil }
                let kStart = i + 1; var kEnd = kStart
                while kEnd < count {
                    let c = buf[kEnd]
                    if c == 0x5C || c < 0x20 { return nil }
                    if c == 0x22 { break }
                    kEnd += 1
                }
                guard kEnd < count else { return nil }
                i = kEnd + 1
                while i < count && isWS(buf[i]) { i += 1 }
                guard i < count, buf[i] == 0x3A else { return nil }
                i += 1
                while i < count && isWS(buf[i]) { i += 1 }
                guard i < count else { return nil }
                switch kEnd - kStart {
                case 3 where eq(buf, kStart, "key"):
                    guard let v = readSimpleString() else { return nil }; key = v
                case 3 where eq(buf, kStart, "cef"):
                    guard let v = readSimpleString() else { return nil }; cef = v
                case 3 where eq(buf, kStart, "url"):
                    guard let v = readSimpleString() else { return nil }; urlStr = v
                case 4 where eq(buf, kStart, "size"):
                    guard let v = readInt64() else { return nil }; size = v
                case 6 where eq(buf, kStart, "schema"):
                    guard let v = readInt64(), let intVal = Int(exactly: v) else { return nil }; schema = intVal
                case 6 where eq(buf, kStart, "sha256"):
                    guard let v = readSimpleString() else { return nil }; sha256 = v
                case 6 where eq(buf, kStart, "folder"):
                    guard let v = readSimpleString() else { return nil }; folder = v
                case 7 where eq(buf, kStart, "team_id"):
                    if buf[i] == 0x6E, i + 4 <= count, buf[i + 1] == 0x75, buf[i + 2] == 0x6C, buf[i + 3] == 0x6C {
                        teamID = nil; i += 4
                    } else {
                        guard let v = readSimpleString() else { return nil }; teamID = v
                    }
                case 8 where eq(buf, kStart, "chromium"):
                    guard let v = readSimpleString() else { return nil }; chromium = v
                case 8 where eq(buf, kStart, "shim_abi"):
                    guard let v = readSimpleString() else { return nil }; shimABI = v
                default:
                    return nil
                }
                while i < count && isWS(buf[i]) { i += 1 }
                guard i < count else { return nil }
                if buf[i] == 0x2C { i += 1; while i < count && isWS(buf[i]) { i += 1 }; continue }
                guard buf[i] == 0x7D else { return nil }
                i += 1; while i < count && isWS(buf[i]) { i += 1 }
                guard i == count else { return nil }
                break
            }
            guard let schema, let key, let cef, let chromium, let shimABI, let sha256, let size,
                  let urlStr, !urlStr.isEmpty, let url = URL(string: urlStr), let folder else { return nil }
            return ChromiumRuntimePin(schema: schema, key: key, cef: cef, chromium: chromium, shimABI: shimABI,
                                      sha256: sha256, size: size, url: url, teamID: teamID, folder: folder)
        }
    }

    @inline(__always)
    private static func eq(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { litBuf in
            guard let b = buf.baseAddress, let l = litBuf.baseAddress else { return false }
            return memcmp(b + start, l, litBuf.count) == 0
        }
    }

    /// The pin in `resourcesDirectory`, nil when the app has none or it is invalid.
    ///
    /// - Parameter resourcesDirectory: The app's `Contents/Resources` folder.
    public static func bundled(in resourcesDirectory: URL) -> ChromiumRuntimePin? {
        guard let data = try? Data(contentsOf: resourcesDirectory.appending(path: resourceName)) else { return nil }
        return try? decode(data)
    }

    /// The pin when every value is well formed.
    ///
    /// - Throws: ``Invalid`` naming the first bad value.
    public func validated() throws(Invalid) -> ChromiumRuntimePin {
        guard schema == 1 else { throw .schema(schema) }
        guard Self.isLowercaseHex(key, exactBytes: 16) else { throw .key }
        guard Self.isLowercaseHex(sha256, exactBytes: 64) else { throw .sha256 }
        guard size > 0 else { throw .size }
        guard Self.isAllowedURL(url) else { throw .url }
        guard Self.isValidFolder(folder) else { throw .folder }
        if let teamID, !Self.isValidTeamID(teamID) {
            throw .teamID
        }
        return self
    }

    private static func isLowercaseHex(_ text: String, exactBytes: Int) -> Bool {
        guard text.utf8.count == exactBytes else { return false }
        return text.utf8.withContiguousStorageIfAvailable { buf in
            for b in buf where !((b &- 0x30) < 10 || (b &- 0x61) < 6) { return false }
            return true
        } ?? text.utf8.allSatisfy { ($0 &- 0x30) < 10 || ($0 &- 0x61) < 6 }
    }

    private static func isValidFolder(_ folder: String) -> Bool {
        let fast: Bool? = folder.utf8.withContiguousStorageIfAvailable { buf -> Bool? in
            let n = buf.count
            guard n > 0 else { return false }
            for b in buf {
                if b >= 0x80 || b == 0x0D { return nil } // non-ASCII or CR -> exact Character count fallback
                if b == 0x2F { return false } // '/'
            }
            if n > 128 || buf[0] == 0x2E { return false }
            if n >= 4 && buf[n - 4] == 0x2E && buf[n - 3] == 0x61 && buf[n - 2] == 0x70 && buf[n - 1] == 0x70 {
                return false
            }
            return true
        } ?? nil
        if let fast { return fast }
        return !folder.isEmpty && folder.count <= 128 && !folder.contains("/") && !folder.hasPrefix(".") && !folder.hasSuffix(".app")
    }

    private static func isValidTeamID(_ teamID: String) -> Bool {
        guard !teamID.isEmpty else { return false }
        return teamID.utf8.withContiguousStorageIfAvailable { buf in
            for b in buf where !((b &- 0x41) < 26 || (b &- 0x30) < 10) { return false }
            return true
        } ?? teamID.utf8.allSatisfy { ($0 &- 0x41) < 26 || ($0 &- 0x30) < 10 }
    }

    /// https anywhere; http only to a loopback host (local tests and dogfood).
    static func isAllowedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme else { return false }
        let len = scheme.utf8.count
        if len == 5, equalsASCIIIgnoreCase(scheme, "https") {
            return url.host() != nil
        }
        if len == 4, equalsASCIIIgnoreCase(scheme, "http") {
            switch url.host() {
            case "127.0.0.1", "localhost", "::1": return true
            default: return false
            }
        }
        return false
    }

    private static func equalsASCIIIgnoreCase(_ text: String, _ lowerASCII: StaticString) -> Bool {
        text.utf8.withContiguousStorageIfAvailable { buf in
            lowerASCII.withUTF8Buffer { lit in
                guard buf.count == lit.count else { return false }
                for i in 0..<buf.count {
                    let b = buf[i]
                    let folded = (b &- 0x41) < 26 ? (b | 0x20) : b
                    if folded != lit[i] { return false }
                }
                return true
            }
        } ?? (text.lowercased() == lowerASCII.withUTF8Buffer { String(decoding: $0, as: UTF8.self) })
    }
}

extension Character {
    var isLowercaseHex: Bool { ("0"..."9").contains(self) || ("a"..."f").contains(self) }
}
