public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// New system crash and hang reports (`.ips`) of cmux processes in
/// `~/Library/Logs/DiagnosticReports`. Each becomes one `crash` event naming the process,
/// the report kind and the exception; the report's path goes in the context.
public struct CrashReportErrorSource: ErrorHarvestSource {
    public let id: String
    /// The reports folder.
    public let directory: URL
    /// Report file names must start with one of these (case-insensitive).
    public let prefixes: [String]
    /// The first harvest looks back this far.
    public let firstLookBack: TimeInterval

    /// Makes the source.
    public init(id: String = "crash-reports",
                directory: URL = FileManager().homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports"),
                prefixes: [String] = ["cmux", "acpmux", "optchat", "cmux-tui"], firstLookBack: TimeInterval = 7 * 86400) {
        self.id = id
        self.directory = directory
        self.prefixes = prefixes.map { $0.lowercased() }
        self.firstLookBack = firstLookBack
    }

    @concurrent public func collect(after cursor: String?) async throws -> ErrorHarvest {
        let files = FileManager()
        let since = cursor.flatMap(Double.init).map { Date(timeIntervalSince1970: $0 / 1000) }
            ?? Date().addingTimeInterval(-firstLookBack)
        let names = (try? files.contentsOfDirectory(atPath: directory.path)) ?? []
        var newest = since
        var events: [ErrorEvent] = []
        for name in names where name.hasSuffix(".ips") && prefixes.contains(where: { Self.hasCaseInsensitivePrefix(name, prefix: $0) }) {
            let url = directory.appendingPathComponent(name)
            guard let modified = (try? files.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
                  modified > since else { continue }
            newest = max(newest, modified)
            events.append(Self.event(report: url, modified: modified))
        }
        let ms = Int64((newest.timeIntervalSince1970 * 1000).rounded(.up))
        return ErrorHarvest(events: events, cursor: String(ms))
    }

    static func event(report url: URL, modified: Date) -> ErrorEvent {
        let head = (try? FileHandle(forReadingFrom: url)).flatMap { handle -> Data? in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 64 << 10)
        } ?? Data()
        return parseEvent(head: head, report: url, modified: modified)
    }

    /// Parses up to 64 KiB of an `.ips` report directly in UTF-8 bytes using `memchr`-accelerated
    /// scanning without decoding the full buffer or invoking `NSRegularExpression`.
    static func parseEvent(head: Data, report url: URL, modified: Date) -> ErrorEvent {
        let header: [String: Any]
        if let nl = head.firstIndex(of: 0x0A) {
            let firstLine = head[head.startIndex..<nl]
            header = firstLine.isEmpty
                ? [:]
                : ((try? JSONSerialization.jsonObject(with: Data(firstLine)) as? [String: Any]) ?? [:])
        } else if !head.isEmpty {
            header = (try? JSONSerialization.jsonObject(with: head) as? [String: Any]) ?? [:]
        } else {
            header = [:]
        }

        let app = header["app_name"] as? String ?? url.deletingPathExtension().lastPathComponent
        let kind: String = switch header["bug_type"] as? String {
        case "309": "crash"
        case "298", "288": "hang"
        case "211": "analytics"
        case let other?: "report \(other)"
        case nil: "report"
        }

        let fields = head.withUnsafeBytes { raw -> (exception: String?, signal: String?, frame: String?) in
            let buf = raw.bindMemory(to: UInt8.self)
            guard let base = buf.baseAddress, buf.count > 0 else { return (nil, nil, nil) }
            let count = buf.count
            let exc = scanExceptionType(base: base, count: count)
            let sig = scanJSONStringValue(key: "\"signal\"", base: base, start: 0, end: count)
            let frm = scanJSONStringValue(key: "\"symbol\"", base: base, start: 0, end: count)
            return (exc, sig, frm)
        }

        let message = ["\(kind) \(app)", fields.exception, fields.signal].compactMap { $0 }.joined(separator: " ")
        var context = ["report": url.path]
        if let version = header["app_version"] as? String { context["version"] = version }
        return ErrorEvent(source: "crash", level: .crash, message: message, topFrame: fields.frame, context: context,
                          date: modified)
    }

    /// Reference `NSRegularExpression` parser (retained for parity and benchmark comparison).
    static func parseEventSlowPath(head: Data, report url: URL, modified: Date) -> ErrorEvent {
        let text = String(decoding: head, as: UTF8.self)
        let header = text.split(separator: "\n", maxSplits: 1).first.flatMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        } ?? [:]
        let app = header["app_name"] as? String ?? url.deletingPathExtension().lastPathComponent
        let kind: String = switch header["bug_type"] as? String {
        case "309": "crash"
        case "298", "288": "hang"
        case "211": "analytics"
        case let other?: "report \(other)"
        case nil: "report"
        }
        let exception = Self.first(Self.exceptionPattern, in: text)
        let signal = Self.first(Self.signalPattern, in: text)
        let frame = Self.first(Self.framePattern, in: text)
        let message = ["\(kind) \(app)", exception, signal].compactMap { $0 }.joined(separator: " ")
        var context = ["report": url.path]
        if let version = header["app_version"] as? String { context["version"] = version }
        return ErrorEvent(source: "crash", level: .crash, message: message, topFrame: frame, context: context,
                          date: modified)
    }

    // MARK: - Direct memchr-Accelerated UTF-8 Scanners

    private static func scanExceptionType(base: UnsafePointer<UInt8>, count: Int) -> String? {
        let keyLen = 11 // "\"exception\""
        guard count >= keyLen + 10 else { return nil }
        let limit = count - keyLen
        var i = 0
        while i <= limit {
            guard let foundPtr = memchr(base.advanced(by: i), 0x65, limit - i + 1) else { return nil } // 'e'
            let ePos = UnsafeRawPointer(base).distance(to: foundPtr)
            let qPos = ePos - 1
            if qPos >= i, base[qPos] == 0x22, qPos <= limit, eq(base, qPos, "\"exception\"") {
                var p = qPos + keyLen
                while p < count, isASCIISpace(base[p]) { p += 1 }
                if p < count, base[p] == 0x3A {
                    p += 1
                    while p < count, isASCIISpace(base[p]) { p += 1 }
                    if p < count, base[p] == 0x7B {
                        let bodyStart = p + 1
                        let bodyEnd: Int
                        if let closePtr = memchr(base.advanced(by: bodyStart), 0x7D, count - bodyStart) {
                            bodyEnd = UnsafeRawPointer(base).distance(to: closePtr)
                        } else {
                            bodyEnd = count
                        }
                        if let found = scanJSONStringValue(key: "\"type\"", base: base, start: bodyStart, end: bodyEnd) {
                            return found
                        }
                        i = bodyEnd + 1
                        continue
                    }
                }
            }
            i = ePos + 1
        }
        return nil
    }

    private static func scanJSONStringValue(
        key: StaticString,
        base: UnsafePointer<UInt8>,
        start: Int,
        end: Int
    ) -> String? {
        let keyLen = key.utf8CodeUnitCount
        guard end - start >= keyLen + 4 else { return nil }
        return key.withUTF8Buffer { kbuf -> String? in
            let anchor = Int32(kbuf[1])
            let limit = end - keyLen
            var i = start
            while i <= limit {
                guard let foundPtr = memchr(base.advanced(by: i), anchor, limit - i + 2) else { return nil }
                let aPos = UnsafeRawPointer(base).distance(to: foundPtr)
                let qPos = aPos - 1
                if qPos >= i, qPos <= limit, base[qPos] == 0x22 {
                    var matched = true
                    var j = 2
                    while j < keyLen {
                        if base[qPos + j] != kbuf[j] { matched = false; break }
                        j += 1
                    }
                    if matched {
                        var p = qPos + keyLen
                        while p < end, isASCIISpace(base[p]) { p += 1 }
                        if p < end, base[p] == 0x3A {
                            p += 1
                            while p < end, isASCIISpace(base[p]) { p += 1 }
                            if p < end, base[p] == 0x22 {
                                let valStart = p + 1
                                if valStart < end,
                                   let endQuotePtr = memchr(base.advanced(by: valStart), 0x22, end - valStart) {
                                    let valEnd = UnsafeRawPointer(base).distance(to: endQuotePtr)
                                    if valEnd > valStart {
                                        return String(
                                            decoding: UnsafeBufferPointer(start: base.advanced(by: valStart), count: valEnd - valStart),
                                            as: UTF8.self
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                i = aPos + 1
            }
            return nil
        }
    }

    private static func hasCaseInsensitivePrefix(_ name: String, prefix: String) -> Bool {
        let nameUTF8 = name.utf8
        let prefUTF8 = prefix.utf8
        guard nameUTF8.count >= prefUTF8.count else { return false }
        var ni = nameUTF8.startIndex
        for pb in prefUTF8 {
            let nb = nameUTF8[ni]
            if nb >= 0x80 || pb >= 0x80 {
                return name.lowercased().hasPrefix(prefix)
            }
            let lower = (nb >= 0x41 && nb <= 0x5A) ? (nb | 0x20) : nb
            if lower != pb { return false }
            ni = nameUTF8.index(after: ni)
        }
        return true
    }

    @inline(__always) private static func isASCIISpace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    @inline(__always) private static func eq(_ base: UnsafePointer<UInt8>, _ i: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { buf in
            for j in 0..<buf.count { if base[i + j] != buf[j] { return false } }
            return true
        }
    }

    private static let exceptionPattern = try? NSRegularExpression(pattern: #""exception"\s*:\s*\{[^}]*"type"\s*:\s*"([^"]+)""#)
    private static let signalPattern = try? NSRegularExpression(pattern: #""signal"\s*:\s*"([^"]+)""#)
    private static let framePattern = try? NSRegularExpression(pattern: #""symbol"\s*:\s*"([^"]+)""#)

    private static func first(_ regex: NSRegularExpression?, in text: String) -> String? {
        guard let regex,
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}
