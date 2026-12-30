public import Foundation

/// The parts of a macOS crash report (`.ips`, bug type 309) that a Sentry
/// event needs: process, exception, the crashed thread's frames and the
/// loaded images. Frames keep only image offsets and the system's own
/// symbol names; Sentry symbolicates cmux's frames from the uploaded debug
/// files. Paths are reduced to file names.
public nonisolated struct SystemCrashReport: Sendable, Equatable {
    public struct Frame: Sendable, Equatable {
        public var imageIndex: Int
        public var imageOffset: UInt64
        public var symbol: String?
        /// The offset into ``symbol`` macOS gave (`symbolLocation`), nil without a symbol.
        public var symbolLocation: UInt64?

        /// - Parameters:
        ///   - imageIndex: The frame's image in ``SystemCrashReport/images``.
        ///   - imageOffset: Its offset from the image header.
        ///   - symbol: The name macOS gave, nil for a stripped image.
        ///   - symbolLocation: The offset into `symbol`.
        public init(imageIndex: Int, imageOffset: UInt64, symbol: String?, symbolLocation: UInt64? = nil) {
            self.imageIndex = imageIndex
            self.imageOffset = imageOffset
            self.symbol = symbol
            self.symbolLocation = symbolLocation
        }
    }

    public struct Image: Sendable, Equatable {
        public var uuid: String
        public var base: UInt64
        public var size: UInt64
        /// The file name only, never the path.
        public var name: String
        public var arch: String?
    }

    public var processName: String
    /// `procPath` as macOS wrote it (the user name already replaced with `USER`).
    public var processPath: String
    public var incident: String?
    /// The crashed build's version as the header gives it (`app_version build_version`), nil when absent.
    public var version: String?
    public var exceptionType: String
    public var signal: String?
    public var termination: String?
    /// The exception codes as macOS wrote them (`0x…, 0x…`).
    public var exceptionCodes: String?
    /// The exception's subtype: for a bad access, the kind and the faulting
    /// address (`KERN_INVALID_ADDRESS at 0x000000000000001e`).
    public var exceptionSubtype: String?
    /// The index of the crashed thread.
    public var faultingThread: Int = 0
    /// The crashed thread's dispatch queue or name, when it had one.
    public var faultingQueue: String?
    /// When the process started.
    public var launched: Date?
    /// When macOS captured the crash.
    public var captured: Date?
    /// Innermost frame first, as in the report.
    public var frames: [Frame]
    /// The throw stack of an Objective-C exception, innermost first.
    public var exceptionFrames: [Frame]
    public var images: [Image]

    /// What a file in the reports folder holds.
    public enum Contents: Sendable, Equatable {
        case crash(SystemCrashReport)
        /// Another report type (hang, spin, resource), or a crash report
        /// without a crashed thread: never sent.
        case other
        /// Not (yet) a whole JSON report: macOS may still be writing it.
        case incomplete
    }

    /// Reads one report: a JSON header line, then the JSON body.
    public static func contents(of data: Data) -> Contents {
        guard let newline = data.firstIndex(of: UInt8(ascii: "\n")),
              let header = try? JSONSerialization.jsonObject(with: data[..<newline]) as? [String: Any] else { return .incomplete }
        guard (header["bug_type"] as? String) == "309" else { return .other }
        guard let body = try? JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any] else {
            return .incomplete
        }
        return SystemCrashReport(header: header, body: body).map(Contents.crash) ?? .other
    }

    /// Parses a crash report; nil for anything else (``contents(of:)``).
    public init?(data: Data) {
        guard case .crash(let report) = Self.contents(of: data) else { return nil }
        self = report
    }

    private init?(header: [String: Any], body: [String: Any]) {
        guard let threads = body["threads"] as? [[String: Any]] else { return nil }
        let faulting = body["faultingThread"] as? Int ?? threads.firstIndex { $0["triggered"] as? Bool == true } ?? 0
        guard threads.indices.contains(faulting) else { return nil }
        processName = body["procName"] as? String ?? header["name"] as? String ?? "unknown"
        processPath = body["procPath"] as? String ?? ""
        incident = body["incident"] as? String ?? header["incident_id"] as? String
        let versionParts = [header["app_version"] as? String, header["build_version"] as? String].compactMap { $0 }
        version = versionParts.isEmpty ? nil : versionParts.joined(separator: " ")
        let exception = body["exception"] as? [String: Any] ?? [:]
        exceptionType = exception["type"] as? String ?? "EXC_CRASH"
        signal = exception["signal"] as? String
        termination = (body["termination"] as? [String: Any])?["indicator"] as? String
        exceptionCodes = exception["codes"] as? String
        exceptionSubtype = exception["subtype"] as? String
        self.faultingThread = faulting
        faultingQueue = threads[faulting]["queue"] as? String ?? threads[faulting]["name"] as? String
        launched = (body["procLaunch"] as? String).flatMap(Self.date)
        captured = (body["captureTime"] as? String).flatMap(Self.date)
        frames = Self.frames(threads[faulting]["frames"])
        exceptionFrames = Self.frames(body["lastExceptionBacktrace"])
        images = (body["usedImages"] as? [[String: Any]] ?? []).map { image in
            Image(uuid: image["uuid"] as? String ?? "",
                  base: (image["base"] as? NSNumber)?.uint64Value ?? 0,
                  size: (image["size"] as? NSNumber)?.uint64Value ?? 0,
                  name: (image["path"] as? String).map(Self.lastPathComponent)
                    ?? image["name"] as? String ?? "",
                  arch: image["arch"] as? String)
        }
    }

    private static func frames(_ value: Any?) -> [Frame] {
        (value as? [[String: Any]] ?? []).compactMap { frame in
            guard let index = frame["imageIndex"] as? Int, let offset = frame["imageOffset"] as? NSNumber else { return nil }
            return Frame(imageIndex: index, imageOffset: offset.uint64Value, symbol: frame["symbol"] as? String,
                         symbolLocation: (frame["symbolLocation"] as? NSNumber)?.uint64Value)
        }
    }

    /// The process's life from launch to the crash capture, nil when the report lacks either time.
    public var uptime: TimeInterval? {
        guard let launched, let captured else { return nil }
        return captured.timeIntervalSince(launched)
    }

    private static let makeDateFormatter: @Sendable () -> DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"; return f
    }

    private static let pow10: (Double, Double, Double, Double, Double, Double, Double, Double, Double) = (
        1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9
    )

    /// A report time (`2026-10-27 21:03:37.6504 -0700`); the fraction has 2 to 6 digits.
    static func date(_ text: String) -> Date? {
        if let fast = parseDateFast(text) { return fast }
        return dateSlowPath(text)
    }

    /// Fast UTF-8 parser for canonical `YYYY-MM-DD HH:MM:SS[.fraction] ±HHMM` avoiding `DateFormatter` and string splits.
    private static func parseDateFast(_ text: String) -> Date? {
        var it = text.utf8.makeIterator()
        func d() -> Int? { guard let b = it.next(), b >= 0x30 && b <= 0x39 else { return nil }; return Int(b &- 0x30) }
        guard let y1 = d(), let y2 = d(), let y3 = d(), let y4 = d(), it.next() == 0x2D,
              let m1 = d(), let m2 = d(), it.next() == 0x2D, let d1 = d(), let d2 = d(), it.next() == 0x20,
              let h1 = d(), let h2 = d(), it.next() == 0x3A, let n1 = d(), let n2 = d(), it.next() == 0x3A,
              let s1 = d(), let s2 = d(), let sep = it.next() else { return nil }
        let yr = y1 * 1000 + y2 * 100 + y3 * 10 + y4, mo = m1 * 10 + m2, dy = d1 * 10 + d2
        let hr = h1 * 10 + h2, mn = n1 * 10 + n2, sc = s1 * 10 + s2
        let leap = (yr % 4 == 0 && yr % 100 != 0) || yr % 400 == 0
        let maxDay: Int = switch mo {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: leap ? 29 : 28
        default: 0
        }
        guard yr >= 1600, dy >= 1 && dy <= maxDay, hr <= 23, mn <= 59, sc <= 59 else { return nil }

        var fraction = 0.0, hasFraction = false
        if sep == 0x2E {
            var fracNum = 0, fracDigits = 0, nextByte: UInt8?
            while let b = it.next() {
                if b == 0x20 { nextByte = b; break }
                guard b >= 0x30 && b <= 0x39, fracDigits < 9 else { return nil }
                fracNum = fracNum * 10 + Int(b &- 0x30)
                fracDigits &+= 1
            }
            guard nextByte == 0x20, fracDigits >= 1 else { return nil }
            let scale: Double = switch fracDigits {
            case 1: pow10.0; case 2: pow10.1; case 3: pow10.2; case 4: pow10.3; case 5: pow10.4
            case 6: pow10.5; case 7: pow10.6; case 8: pow10.7; default: pow10.8
            }
            fraction = Double(fracNum) / scale
            hasFraction = true
        } else if sep != 0x20 {
            return nil
        }

        guard let signByte = it.next(), signByte == 0x2B || signByte == 0x2D,
              let zh1 = d(), let zh2 = d(), let zm1 = d(), let zm2 = d(), it.next() == nil else { return nil }
        let zh = zh1 * 10 + zh2, zm = zm1 * 10 + zm2
        guard zh <= 14 && zm <= 59 else { return nil }
        let offset = (signByte == 0x2B ? 1 : -1) * (zh * 3_600 + zm * 60)
        let y = mo <= 2 ? yr - 1 : yr, era = y / 400, yoe = y - era * 400
        let doy = (153 * (mo > 2 ? mo - 3 : mo + 9) + 2) / 5 + dy - 1
        let days = era * 146_097 + (yoe * 365 + yoe / 4 - yoe / 100 + doy) - 719_468
        let epoch = days * 86_400 + hr * 3_600 + mn * 60 + sc - offset
        let whole = Date(timeIntervalSinceReferenceDate: Double(epoch - 978_307_200))
        return hasFraction ? whole.addingTimeInterval(fraction) : whole
    }

    private static func dateSlowPath(_ text: String) -> Date? {
        let parts = text.split(separator: " ")
        guard parts.count == 3 else { return nil }
        let clock = parts[1].split(separator: ".", maxSplits: 1)
        let dict = Thread.current.threadDictionary, key = "cmux.SystemCrashReport.date"
        let formatter = (dict[key] as? DateFormatter) ?? { let f = makeDateFormatter(); dict[key] = f; return f }()
        guard let time = clock.first, let whole = formatter.date(from: "\(parts[0]) \(time) \(parts[2])") else { return nil }
        guard clock.count == 2, let fraction = Double("0." + clock[1]) else { return whole }
        return whole.addingTimeInterval(fraction)
    }

    /// Whether the crashed process is a binary inside `bundlePath` other
    /// than the app's own executable (whose crashes Sentry records itself).
    /// macOS writes `/Users/USER/` for the home folder; both sides are
    /// compared in that form.
    public func isHelper(ofBundle bundlePath: String, mainExecutable: String?) -> Bool {
        let path = Self.anonymized(processPath)
        let bundle = Self.anonymized(bundlePath)
        guard !bundle.isEmpty, path.hasPrefix(bundle.hasSuffix("/") ? bundle : bundle + "/") else { return false }
        if let main = mainExecutable, path == Self.anonymized(main) { return false }
        return true
    }

    /// `/Users/<name>/` as `/Users/USER/`.
    static func anonymized(_ path: String) -> String {
        guard path.hasPrefix("/Users/") else { return path }
        let utf8 = path.utf8
        let start = utf8.index(utf8.startIndex, offsetBy: 7)
        var cursor = start
        while cursor < utf8.endIndex && utf8[cursor] != 0x2F { cursor = utf8.index(after: cursor) }
        if utf8.distance(from: start, to: cursor) == 4 {
            let i1 = utf8.index(after: start), i2 = utf8.index(after: i1), i3 = utf8.index(after: i2)
            if utf8[start] == 0x55 && utf8[i1] == 0x53 && utf8[i2] == 0x45 && utf8[i3] == 0x52 { return path }
        }
        return cursor < utf8.endIndex ? "/Users/USER" + path[cursor...] : "/Users/USER"
    }

    /// Pure UTF-8 equivalent of `(path as NSString).lastPathComponent` without ObjC bridging.
    static func lastPathComponent(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let utf8 = path.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != 0x2F { break }
            end = prev
        }
        if end == utf8.startIndex { return "/" }
        var start = end
        while start > utf8.startIndex {
            let prev = utf8.index(before: start)
            if utf8[prev] == 0x2F { break }
            start = prev
        }
        if start == utf8.startIndex && end == utf8.endIndex { return path }
        return String(path[start..<end])
    }
}
