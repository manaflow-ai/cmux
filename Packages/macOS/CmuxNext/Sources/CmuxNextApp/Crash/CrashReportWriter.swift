import CmuxNextBrowser; import Foundation; import os

/// Writes crash reports into `~/Library/Logs/cmux-next/`: one JSON file per
/// Chromium helper or renderer failure and per app crash found at launch.
/// Reports hold no typed text or page content (no URL, title or terminal
/// text): process kind, reason, code, times, the app's bundle and version,
/// and for an app crash the path of macOS's own `.ips` report.
///
/// Files are written off the main thread; the folder keeps the newest
/// `retain` reports.
nonisolated struct CrashReportWriter: Sendable {
    let directory: URL; let bundleID: String; let version: String; var retain = 100

    static func standard(bundleID: String?) -> CrashReportWriter {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/cmux-next", directoryHint: .isDirectory)
        let info = Bundle.main.infoDictionary ?? [:]
        let version = [info["CFBundleShortVersionString"] as? String, info["CFBundleVersion"] as? String]
            .compactMap { $0 }.joined(separator: " ")
        return CrashReportWriter(directory: logs, bundleID: bundleID ?? "unknown", version: version.isEmpty ? "unknown" : version)
    }

    /// The JSON object of a Chromium process failure.
    func report(for record: BrowserCrashRecord) -> [String: Any] {
        var object: [String: Any] = [
            "kind": "chromium", "date": Self.iso(record.date), "process_type": record.processType,
            "reason": record.reason.rawValue, "source": record.source.rawValue, "bundle_id": bundleID, "version": version,
        ]
        if let subType = record.subType { object["sub_type"] = subType }
        if let pid = record.pid { object["pid"] = Int(pid) }
        if let code = record.code { object["code"] = code }
        if let text = record.codeDescription { object["code_text"] = text }
        if let tab = record.tab { object["tab"] = tab.rawValue }
        return object
    }

    /// A report object as JSON bytes (Sendable, for the write off main).
    static func encode(_ object: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8) }

    /// Writes `data` as `<bundle>-<name>-<timestamp>.json` and returns the
    /// file, or nil when the folder cannot be written. Call off the main
    /// thread.
    @discardableResult
    func write(_ data: Data, name: String, date: Date = Date()) -> URL? {
        let file = directory.appending(path: "\(Self.safe(bundleID))-\(Self.safe(name))-\(Self.stamp(date)).json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic); prune(); return file
        } catch {
            Logger(subsystem: "com.cmuxterm.app.next", category: "crash").error("crash report write failed: \(String(describing: error), privacy: .public)"); return nil
        }
    }

    /// Writes the report of `record` on a utility queue.
    func writeInBackground(_ record: BrowserCrashRecord) {
        let data = Self.encode(report(for: record)), name = "chromium-\(record.processType)", date = record.date
        Task.detached(priority: .utility) { self.write(data, name: name, date: date) }
    }

    private func prune() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let reports = files.filter { $0.pathExtension == "json" }
        guard reports.count > retain else { return }
        let dated = reports.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for (file, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(reports.count - retain) { try? FileManager.default.removeItem(at: file) }
    }

    private static func civil(_ days: Int64) -> (Int, Int, Int) {
        let z = days &+ 719_468, era = (z >= 0 ? z : z &- 146_096) / 146_097, doe = z &- era &* 146_097
        let yoe = (doe &- doe / 1_460 &+ doe / 36_524 &- doe / 146_096) / 365, doy = doe &- (365 &* yoe &+ yoe / 4 &- yoe / 100)
        let mp = (5 &* doy &+ 2) / 153, m = Int(mp < 10 ? mp &+ 3 : mp &- 9)
        return (Int(yoe &+ era &* 400 &+ (m <= 2 ? 1 : 0)), m, Int(doy &- (153 &* mp &+ 2) / 5 &+ 1))
    }

    private static func put(_ v: Int, _ digits: Int, into b: UnsafeMutableBufferPointer<UInt8>, at o: Int) {
        var x = v; for k in stride(from: digits &- 1, through: 0, by: -1) { b[o &+ k] = UInt8(0x30 &+ (x % 10)); x /= 10 }
    }

    static func iso(_ date: Date) -> String {
        let t = date.timeIntervalSince1970
        guard t.isFinite, t >= 0, t < 253_402_300_799.0 else { return date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted)) }
        let sec = Int64(t), ms = min(max(Int((t - Double(sec)) * 1_000.0), 0), 999), sod = Int(sec % 86_400), (y, m, d) = civil(sec / 86_400)
        return String(unsafeUninitializedCapacity: 24) { b in
            put(y, 4, into: b, at: 0); b[4] = 0x2D; put(m, 2, into: b, at: 5); b[7] = 0x2D; put(d, 2, into: b, at: 8); b[10] = 0x54
            put(sod / 3_600, 2, into: b, at: 11); b[13] = 0x3A; put((sod % 3_600) / 60, 2, into: b, at: 14); b[16] = 0x3A; put(sod % 60, 2, into: b, at: 17)
            b[19] = 0x2E; put(ms, 3, into: b, at: 20); b[23] = 0x5A; return 24
        }
    }

    static func stamp(_ date: Date) -> String {
        let t = date.timeIntervalSince1970
        guard t.isFinite, t >= 86_400.0, t < 253_402_214_400.0 else {
            let c = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
            return String(format: "%04d%02d%02d-%02d%02d%02d-%03d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0, (c.nanosecond ?? 0) / 1_000_000)
        }
        let sec = Int64(t), ms = min(max(Int(((t - Double(sec)) * 1_000_000_000.0).rounded(.towardZero)) / 1_000_000, 0), 999)
        let loc = sec &+ Int64(TimeZone.current.secondsFromGMT(for: date)), days = loc >= 0 ? loc / 86_400 : (loc &- 86_399) / 86_400
        let sod = Int(loc &- days &* 86_400), (y, m, d) = civil(days)
        return String(unsafeUninitializedCapacity: 19) { b in
            put(y, 4, into: b, at: 0); put(m, 2, into: b, at: 4); put(d, 2, into: b, at: 6); b[8] = 0x2D
            put(sod / 3_600, 2, into: b, at: 9); put((sod % 3_600) / 60, 2, into: b, at: 11); put(sod % 60, 2, into: b, at: 13); b[15] = 0x2D; put(ms, 3, into: b, at: 16); return 19
        }
    }

    static func safe(_ text: String) -> String {
        var copy = text
        let fast: String? = copy.withUTF8 { bytes in
            var dirty = false
            for b in bytes { if (b & 0x80) != 0 { return nil }; if !((b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2E || b == 0x2D) { dirty = true } }
            if !dirty { return text }
            return String(unsafeUninitializedCapacity: bytes.count) { buf in
                for i in 0..<bytes.count { let b = bytes[i]; buf[i] = ((b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2E || b == 0x2D) ? b : 0x5F }
                return bytes.count
            }
        }
        return fast ?? String(text.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
    }
}
