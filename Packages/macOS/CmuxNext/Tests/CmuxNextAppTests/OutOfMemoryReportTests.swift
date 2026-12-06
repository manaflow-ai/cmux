@testable import CmuxNextApp
@testable import CmuxNextCrashReporting
import CmuxNextCompat
import Darwin
import Foundation
import Sentry
import Testing

/// Lawrence, 2026-11-24: "do we have sentry for like out of memory issues". Before this, Sentry had memory pressure
/// transitions only: no cmux-next event ever said a cmux process was killed for memory. A jetsam kill is a SIGKILL
/// (no handler, no crash report), and the one launch-time check needed a 4 GB footprint in the app's last marker
/// write. On 2026-12-03 a cmux-next `cmux` process reached 46.8 GB on a teammate's Mac; macOS wrote 13 jetsam records
/// naming it the largest process in 11 minutes, and Sentry got nothing.
nonisolated struct OutOfMemoryReportTests {
    // MARK: Fixtures

    static let daemonUUID = "4c4c44bc-5555-3144-a187-56fa56701093"
    static let helperUUID = "80b082f0-8b7e-31ef-8081-b8ae532b5168"
    static let appUUID = "20ef58bc-22f6-3d6d-804f-066adedc5846"
    /// 24 MHz: `mach_absolute_time` on Apple silicon.
    static let ticks = 24_000_000.0

    /// A jetsam record in the shape macOS writes (header line, then the body), 16 KB pages.
    static func record(largest: String = "cmux", processes: [[String: Any]]) -> Data {
        let header = #"{"bug_type":"298","timestamp":"2026-12-03 16:37:04.00 -0800","os_version":"macOS 27.2.1"}"#
        let body: [String: Any] = ["pageSize": 16_384, "largestProcess": largest, "processes": processes,
                                   "memoryStatus": ["pageSize": 16_384, "compressorSize": 1_007_808]]
        let json = try! JSONSerialization.data(withJSONObject: body)
        return Data((header + "\n").utf8) + json
    }

    static func process(pid: Int32, name: String, uuid: String, megabytes: Int, peak: Int? = nil, seconds: Double,
                        reason: String? = nil) -> [String: Any] {
        var entry: [String: Any] = ["pid": pid, "name": name, "uuid": uuid.uppercased(), "rpages": megabytes * 64,
                                    "lifetimeMax": (peak ?? megabytes) * 64, "age": Int(seconds * ticks)]
        if let reason { entry["reason"] = reason }
        return entry
    }

    /// The 2026-12-03 record: a 46.8 GB daemon the largest, a renderer killed, a system daemon killed.
    static let incident = record(processes: [
        process(pid: 23172, name: "cmux", uuid: daemonUUID, megabytes: 46_810, seconds: 3_669),
        process(pid: 777, name: "cmux Helper (Renderer)", uuid: helperUUID, megabytes: 100, peak: 200, seconds: 600,
                reason: "per-process-limit"),
        process(pid: 5, name: "secd", uuid: "607c482e-02b0-3937-99bb-d40043da8852", megabytes: 6, seconds: 10, reason: "low-swap"),
    ])

    /// A thin arm64 Mach-O header with one `LC_UUID`.
    static func machO(uuid: String) -> Data {
        var data = Data()
        func word(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        word(0xFEED_FACF); word(0x0100_000C); word(0); word(2); word(1); word(24); word(0); word(0)
        word(0x1B); word(24)
        let parsed = UUID(uuidString: uuid)!.uuid
        withUnsafeBytes(of: parsed) { data.append(contentsOf: $0) }
        return data
    }

    /// A bundle with the app executable, the Rust multicall in `bin` (and its `acpmux` symlink) and a helper app.
    static func bundle(in root: URL) throws -> (bundle: URL, main: URL) {
        let app = root.appending(path: "cmux NIGHTLY.app")
        let manager = FileManager.default
        let main = app.appending(path: "Contents/MacOS/cmux")
        let bin = app.appending(path: "Contents/Resources/bin")
        let helper = app.appending(path: "Contents/Frameworks/cmux Helper (Renderer).app/Contents/MacOS")
        for folder in [main.deletingLastPathComponent(), bin, helper] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        try machO(uuid: appUUID).write(to: main)
        try machO(uuid: daemonUUID).write(to: bin.appending(path: "cmux"))
        try manager.createSymbolicLink(at: bin.appending(path: "acpmux"), withDestinationURL: bin.appending(path: "cmux"))
        try Data("#!/bin/sh\n".utf8).write(to: bin.appending(path: "cmux-code-mode-macos-profile"))
        try machO(uuid: helperUUID).write(to: helper.appending(path: "cmux Helper (Renderer)"))
        return (app, main)
    }

    static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "oom-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The parts of a captured event the tests read (an `Event` is not Sendable).
    struct Sent: Sendable, Equatable {
        var tags: [String: String]
        var fingerprint: [String]
        var ints: [String: Int]
        var lists: [String: [String]]

        init(_ event: Event) {
            tags = event.tags ?? [:]
            fingerprint = event.fingerprint ?? []
            ints = (event.extra ?? [:]).compactMapValues { $0 as? Int }
            lists = (event.extra ?? [:]).compactMapValues { $0 as? [String] }
        }
    }

    /// Captured events, from the forwarder's queue.
    final class Captured: Sendable {
        private let events = Mutex<[Sent]>([])
        var all: [Sent] { events.withLock { $0 } }
        func add(_ event: Event) {
            let sent = Sent(event)
            events.withLock { $0.append(sent) }
        }
    }

    // MARK: The jetsam record

    @Test func aJetsamRecordGivesEachProcessItsFootprintPeakUptimeAndReason() throws {
        guard case .jetsam(let record) = JetsamEventRecord.contents(of: Self.incident, ticksPerSecond: Self.ticks) else {
            Issue.record("a bug type 298 report is a jetsam record"); return
        }
        let ours: Set<String> = [Self.daemonUUID, Self.helperUUID]
        #expect(record.killed(among: ours).map(\.pid) == [777], "only cmux processes, only the killed ones")
        let renderer = try #require(record.killed(among: ours).first)
        #expect(renderer.reason == "per-process-limit")
        #expect(renderer.footprintMegabytes == 100)
        #expect(renderer.peakFootprintMegabytes == 200)
        #expect(renderer.uptimeSeconds == 600)
        let largest = try #require(record.largestLiving(among: ours))
        #expect(largest.pid == 23172)
        #expect(largest.footprintMegabytes == 46_810)
        #expect(largest.uptimeSeconds == 3_669)
        #expect(record.largestLiving(among: [Self.helperUUID]) == nil, "another build's cmux is not ours")
        #expect(JetsamEventRecord.contents(of: Data((#"{"bug_type":"309"}"# + "\n{}").utf8)) == .other)
        #expect(JetsamEventRecord.contents(of: Data((#"{"bug_type":"298"}"# + "\n{\"proc").utf8)) == .incomplete)
    }

    @Test func aBundlesExecutablesAreMatchedByMachOUUIDWithoutTheAppItself() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (bundle, main) = try Self.bundle(in: root)
        #expect(MachOUUID.read(main) == [Self.appUUID])
        #expect(MachOUUID.bundleExecutables(at: bundle, excluding: main) == [Self.daemonUUID, Self.helperUUID])
        #expect(MachOUUID.bundleExecutables(at: bundle).contains(Self.appUUID))
    }

    // MARK: The daemon's, a host's and a helper's kill

    @Test func aJetsamRecordNamingTheDaemonOrAHelperSendsOneEvent() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (bundle, main) = try Self.bundle(in: root)
        let reports = root.appending(path: "DiagnosticReports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let captured = Captured()
        let forwarder = SystemCrashForwarder.jetsam(directory: reports, stateFile: root.appending(path: "jetsam.json"),
                                                    bundle: bundle, mainExecutable: main, sends: true, capture: captured.add)
        let start = Date()
        #expect(forwarder.forwardNew(now: start).isEmpty, "the first run only sets the watermark")
        let file = reports.appending(path: "JetsamEvent-2026-12-03-163704.ips")
        try Self.incident.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(5)], ofItemAtPath: file.path)
        try Data("not a jetsam record".utf8).write(to: reports.appending(path: "cmux-2026-12-03-163705.ips"))

        #expect(forwarder.forwardNew(now: start.addingTimeInterval(10)).map(\.lastPathComponent) == [file.lastPathComponent])
        let event = try #require(captured.all.first)
        #expect(captured.all.count == 1, "one event per record")
        #expect(event.tags["memory_event"] == "jetsam_kill")
        #expect(event.tags["process"] == "cmux Helper (Renderer)")
        #expect(event.tags["jetsam_reason"] == "per-process-limit")
        #expect(event.ints["peak_footprint_mb"] == 200)
        #expect(event.ints["uptime_seconds"] == 600)
        #expect(event.lists["other_processes"] == ["cmux:46810"], "the 46.8 GB daemon rides along")
        #expect(event.fingerprint == ["memory-pressure", "jetsam_kill", "cmux Helper (Renderer)"])

        #expect(forwarder.forwardNew(now: start.addingTimeInterval(20)).isEmpty, "a record is sent once")
        #expect(captured.all.count == 1)
    }

    @Test func aRecordWhereCmuxIsOnlyTheLargestIsSentOncePerProcess() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (bundle, main) = try Self.bundle(in: root)
        let reports = root.appending(path: "DiagnosticReports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let captured = Captured()
        let forwarder = SystemCrashForwarder.jetsam(directory: reports, stateFile: root.appending(path: "jetsam.json"),
                                                    bundle: bundle, mainExecutable: main, sends: true, capture: captured.add)
        let start = Date()
        forwarder.forwardNew(now: start)
        // Three records in a row name the same 46.8 GB process the largest; jetsam kills only other processes.
        for index in 1...3 {
            let file = reports.appending(path: "JetsamEvent-2026-12-03-16370\(index).ips")
            try Self.record(processes: [
                Self.process(pid: 23172, name: "cmux", uuid: Self.daemonUUID, megabytes: 46_000 + index, seconds: 3_600),
                Self.process(pid: 5, name: "secd", uuid: "607c482e-02b0-3937-99bb-d40043da8852", megabytes: 6, seconds: 10,
                             reason: "low-swap"),
            ]).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(Double(index))], ofItemAtPath: file.path)
        }
        forwarder.forwardNew(now: start.addingTimeInterval(10))
        #expect(captured.all.count == 1, "one event for the process, not one per record")
        #expect(captured.all.first?.tags["memory_event"] == "jetsam_largest")
        #expect(captured.all.first?.tags["process"] == "cmux")
        #expect(captured.all.first?.ints["footprint_mb"] == 46_001)
    }

    @Test func withCrashReportsOffNoJetsamRecordIsReadOrSent() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (bundle, main) = try Self.bundle(in: root)
        let reports = root.appending(path: "DiagnosticReports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let captured = Captured()
        let forwarder = SystemCrashForwarder.jetsam(directory: reports, stateFile: root.appending(path: "jetsam.json"),
                                                    bundle: bundle, mainExecutable: main, sends: false, capture: captured.add)
        let start = Date()
        forwarder.forwardNew(now: start)
        let file = reports.appending(path: "JetsamEvent-2026-12-03-163704.ips")
        try Self.incident.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(5)], ofItemAtPath: file.path)
        #expect(forwarder.forwardNew(now: start.addingTimeInterval(10)).isEmpty)
        #expect(captured.all.isEmpty, "the crash-report opt-out covers jetsam records")
    }

    // MARK: The app's own end, at the next launch

    static func previousRun(pressure: String? = nil, footprint: Int = 900, peak: Int? = 1_500, signal: Int32? = nil,
                            quitting: Bool = false, reporting: Bool? = true) -> PreviousRunEnd {
        let launched = Date(timeIntervalSince1970: 1_790_000_000)
        var context = CrashContext(updated: launched.addingTimeInterval(60), windows: 1, workspaces: 3,
                                   tabKinds: ["pty", "browser"], focusedPane: "pty", browserEngine: "ready", browserFailures: 0,
                                   footprintMegabytes: footprint, actions: [], memoryPressure: pressure, reporting: reporting)
        context.footprintPeakMegabytes = peak
        context.measured = launched.addingTimeInterval(3_600)
        return PreviousRunEnd(pid: 4242, launched: launched, signal: signal, exception: false, quitting: quitting, context: context)
    }

    @Test func anUnexplainedEndUnderMemoryPressureIsReportedWithItsPeakAndUptime() throws {
        let report = try #require(Self.previousRun(pressure: "critical").memoryExit(jetsamKill: nil, processName: "cmux"))
        #expect(report.kind == .previousOOM)
        #expect(report.footprintMegabytes == 900)
        #expect(report.exit == MemoryExit(process: "cmux", peakFootprintMegabytes: 1_500, uptimeSeconds: 3_600,
                                          memoryPressure: "critical"))
        #expect(report.uptimeNanos == 3_600_000_000_000, "the previous run's uptime, not this launch's")
        let event = Sent(report.event())
        #expect(event.tags["memory_pressure"] == "critical")
        #expect(event.ints["peak_footprint_mb"] == 1_500)
    }

    @Test func aJetsamRecordOfThePreviousRunsPidMakesItAJetsamKill() throws {
        let kill = JetsamEventRecord.Process(pid: 4242, name: "cmux", uuid: Self.appUUID, reason: "low-swap",
                                             footprintMegabytes: 6_000, peakFootprintMegabytes: 7_000, uptimeSeconds: 5_000)
        let report = try #require(Self.previousRun().memoryExit(jetsamKill: kill, processName: "cmux"))
        #expect(report.kind == .jetsamKill)
        #expect(report.footprintMegabytes == 6_000)
        #expect(report.exit?.jetsamReason == "low-swap")
        #expect(report.exit?.peakFootprintMegabytes == 7_000)
        #expect(report.exit?.uptimeSeconds == 5_000)
        let other = JetsamEventRecord.Process(pid: 9, name: "cmux", uuid: Self.appUUID, reason: "low-swap",
                                              footprintMegabytes: 6_000, peakFootprintMegabytes: 7_000, uptimeSeconds: 5_000)
        #expect(Self.previousRun(pressure: "critical").memoryExit(jetsamKill: other, processName: "cmux")?.kind == .previousOOM,
                "another process's kill is not this run's")
    }

    @Test func onlyAnUnexplainedEndUnderPressureOrAHighPeakIsAnOutOfMemoryEnd() {
        #expect(Self.previousRun().memoryExit(jetsamKill: nil, processName: "cmux") == nil,
                "a SIGKILL at normal pressure and a 1.5 GB peak is Force Quit, not memory")
        #expect(Self.previousRun(pressure: "warning").memoryExit(jetsamKill: nil, processName: "cmux") == nil,
                "warning pressure alone is common: a Force Quit then is not memory")
        #expect(Self.previousRun(peak: 5_000).memoryExit(jetsamKill: nil, processName: "cmux") == nil,
                "a peak hours ago at normal pressure is not memory")
        #expect(Self.previousRun(pressure: "warning", peak: 5_000).memoryExit(jetsamKill: nil, processName: "cmux")?.kind == .previousOOM,
                "warning pressure after a 5 GB peak is")
        #expect(Self.previousRun(footprint: 4_096, peak: 4_096).memoryExit(jetsamKill: nil, processName: "cmux")?.kind == .previousOOM,
                "a 4 GB last footprint is, as before")
        #expect(Self.previousRun(pressure: "critical", quitting: true).memoryExit(jetsamKill: nil, processName: "cmux") == nil,
                "a quit someone asked for")
        #expect(Self.previousRun(pressure: "critical", signal: SIGSEGV).memoryExit(jetsamKill: nil, processName: "cmux") == nil,
                "a crash is Sentry's own crash event")
        #expect(Self.previousRun(pressure: "normal").memoryExit(jetsamKill: nil, processName: "cmux") == nil,
                "normal is no pressure")
        #expect(Self.previousRun(pressure: "critical", reporting: false).memoryExit(jetsamKill: nil, processName: "cmux") == nil,
                "a run with crash reports off is never reported by a later run with them on")
        #expect(Self.previousRun(pressure: "critical", reporting: nil).memoryExit(jetsamKill: nil, processName: "cmux") == nil,
                "an older marker, which does not say, counts as off")
    }

    @Test func thePreviousRunsJetsamKillIsFoundByPidAfterItsLaunch() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let launched = Date()
        let file = root.appending(path: "JetsamEvent-2026-12-03-163704.ips")
        try Self.record(processes: [
            Self.process(pid: 4242, name: "cmux", uuid: Self.appUUID, megabytes: 6_000, seconds: 100, reason: "vm-pageshortage"),
        ]).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: launched.addingTimeInterval(60)], ofItemAtPath: file.path)
        let app: Set<String> = [Self.appUUID]
        #expect(JetsamEventRecord.kill(of: 4242, uuids: app, since: launched, in: root)?.reason == "vm-pageshortage")
        #expect(JetsamEventRecord.kill(of: 4243, uuids: app, since: launched, in: root) == nil)
        #expect(JetsamEventRecord.kill(of: 4242, uuids: [Self.helperUUID], since: launched, in: root) == nil,
                "the pid reused by another executable is not the app")
        #expect(JetsamEventRecord.kill(of: 4242, uuids: app, since: launched.addingTimeInterval(120), in: root) == nil,
                "a record from before the run's launch is an older process with the same pid")
    }

    @Test func withCrashReportsOffThePreviousRunsEndIsNotSent() throws {
        let sent = Captured()
        let reporter = MemoryPressureReporter(isEnabled: { false }, sink: { sent.add($0.event()) })
        let report = try #require(Self.previousRun(pressure: "critical").memoryExit(jetsamKill: nil, processName: "cmux"))
        #expect(!reporter.isReporting)
        #expect(!reporter.notePreviousExit(report))
        #expect(sent.all.isEmpty)
    }

    @Test func theRunMarkerKeepsThePressureLevelAndPeakForTheNextLaunch() throws {
        var run = PreviousRun(pid: 4242, launched: Date(timeIntervalSince1970: 1_000), recovery: false, survived: true, signal: nil)
        run.context = Self.previousRun(pressure: "warning").context
        run.context?.footprintPeakMegabytes = nil
        let data = try #require(AppRunMarker.encoding(run, footprint: { (977, 4_321) })())
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let read = try decoder.decode(PreviousRun.self, from: data)
        #expect(read.context?.memoryPressure == "warning")
        #expect(read.context?.footprintMegabytes == 977)
        #expect(read.context?.footprintPeakMegabytes == 4_321)
        #expect(read.context?.reporting == true)
        #expect(read.context?.measured != nil, "each write stamps when the footprint was read: the uptime's lower bound")
    }

    @Test func aCorruptRecordsHugeNumbersNeverTrap() {
        let huge = Self.record(processes: [["pid": 1, "name": "cmux", "uuid": Self.daemonUUID, "rpages": 1e300, "lifetimeMax": -5,
                                            "age": 1.8e19, "reason": "low-swap"]])
        guard case .jetsam(let record) = JetsamEventRecord.contents(of: huge, ticksPerSecond: 1) else {
            Issue.record("still a jetsam record"); return
        }
        let process = record.processes[0]
        #expect(process.peakFootprintMegabytes == 0)
        let report = MemoryPressureReport(kind: .jetsamKill, footprintMegabytes: process.footprintMegabytes,
                                          exit: MemoryExit(process: process.name, uptimeSeconds: Int.max))
        #expect(report.uptimeNanos == .max)
    }
}
