@testable import CmuxNextPages
import Foundation
import Testing

/// The Diagnostics page's reading of `cmux doctor --json` (schema `cmux.doctor/1`): a full report
/// decodes section by section, wrong types read as missing, the error envelope is no report, and
/// the page's model runs the CLI only while the page is seen.
@MainActor @Suite struct DoctorReportTests {
    nonisolated static let sample = Data(#"""
    {
      "schema": "cmux.doctor/1",
      "generated_at": "2026-11-30T23:00:00Z",
      "build": {"version": "0.9.1", "build": 4120, "commit": "6df58a3dc51", "channel": "nightly"},
      "counts": {"pages": 2, "chats": 7, "windows": 1, "zebras": 3, "workspaces": 4, "terminals": 9, "machines": 1, "broken": true},
      "passes": [
        {"name": "sidebar.rows", "count": 120, "total_ms": 812.5, "max_ms": 40.2, "share": 0.31},
        {"name": "chat.layout", "count": 44, "total_ms": 300, "max_ms": 12, "share": 0.12},
        {"count": 3}
      ],
      "stalls": {
        "count": 5, "over_100ms": 2, "over_250ms": 1, "max_ms": 412.0, "main_thread_busy_share": 0.42,
        "worst": [
          {"duration_ms": 412.0, "verdict": "layout", "task_owner": "sidebar",
           "frames": ["SidebarRows.layout", {"symbol": "NSView.layout"}, {"image": "AppKit", "image_offset": 4096}, 7, "a", "b"]}
        ]
      },
      "frames": [{"surface": "sidebar", "count": 600, "over_8_3ms": 40, "over_16_7ms": 12, "p50_ms": 3.1, "p95_ms": 14.0, "max_ms": 51.0}],
      "processes": [
        {"pid": 501, "kind": "app", "name": "cmux NEXT", "cpu_percent": 12.5, "cpu_ms": 9100, "wakeups": 230, "footprint_mb": 812.0},
        {"pid": 502, "kind": "daemon", "name": "cmux-tui", "cpu_percent": 1.0, "cpu_s": 2.5, "rss_mb": 96}
      ],
      "caches": [
        {"name": "cef.tracker", "hits": 90, "misses": 10, "entries": 40},
        {"name": "icons", "hits": 0, "misses": 0, "entries": 0},
        {"name": "fonts", "hit_rate": 0.5}
      ],
      "sources": {"perf.counters": "ok", "app.doctor": "error: timeout", "signposts": "missing"}
    }
    """#.utf8)

    @Test func decodesEverySection() throws {
        let r = try #require(DoctorReport.decode(Self.sample))
        #expect(r.schema == "cmux.doctor/1")
        #expect(r.generatedAt == "2026-11-30T23:00:00Z")
        #expect(r.build == DoctorReport.Build(version: "0.9.1", build: "4120", commit: "6df58a3dc51", channel: "nightly"))
        // The page's order first, then the rest by name; a bool count is not a count.
        #expect(r.counts.map(\.name) == ["windows", "workspaces", "chats", "machines", "terminals", "pages", "zebras"])
        #expect(r.counts.map(\.value) == [1, 4, 7, 1, 9, 2, 3])
        // A pass without a name is dropped.
        #expect(r.passes.map(\.name) == ["sidebar.rows", "chat.layout"])
        #expect(r.passes[0] == DoctorReport.Pass(name: "sidebar.rows", count: 120, totalMs: 812.5, maxMs: 40.2, share: 0.31))
        #expect(r.stalls.count == 5 && r.stalls.over100ms == 2 && r.stalls.over250ms == 1)
        #expect(r.stalls.maxMs == 412 && r.stalls.mainThreadBusyShare == 0.42)
        // Frames: a string, an object's symbol, else image+offset; a number is no frame.
        #expect(r.stalls.worst.first?.frames == ["SidebarRows.layout", "NSView.layout", "AppKit+0x1000", "a", "b"])
        #expect(r.stalls.worst.first?.verdict == "layout" && r.stalls.worst.first?.taskOwner == "sidebar")
        #expect(r.frames == [DoctorReport.Frames(surface: "sidebar", count: 600, over8_3ms: 40, over16_7ms: 12, p50Ms: 3.1, p95Ms: 14, maxMs: 51)])
        #expect(r.processes[0] == DoctorReport.Process(pid: 501, kind: "app", name: "cmux NEXT", cpuPercent: 12.5, cpuMs: 9100, wakeups: 230, memoryMB: 812))
        // An older report's cpu_s and rss_mb still read.
        #expect(r.processes[1].cpuMs == 2500 && r.processes[1].memoryMB == 96 && r.processes[1].wakeups == nil)
        // The hit rate: the report's, else hits over lookups, else none.
        #expect(r.caches.map(\.hitRate) == [0.9, nil, 0.5])
        #expect(r.sources.map(\.name) == ["app.doctor", "perf.counters", "signposts"])
        #expect(r.sources.map(\.state) == ["error: timeout", "ok", "missing"])
    }

    @Test func wrongTypesReadAsMissing() throws {
        let r = try #require(DoctorReport.decode(Data(#"{"build": {"version": true, "commit": 5}, "passes": [{"name": "p", "count": "3", "total_ms": false}], "stalls": [], "frames": {}, "processes": [{"pid": 1e300}]}"#.utf8)))
        #expect(r.build.version == nil && r.build.commit == "5")
        #expect(r.passes == [DoctorReport.Pass(name: "p", count: nil, totalMs: nil, maxMs: nil, share: nil)])
        #expect(r.stalls.worst.isEmpty && r.frames.isEmpty && r.counts.isEmpty)
        #expect(r.processes.first?.pid == nil) // too big for Int: missing, never a trap
    }

    @Test func errorEnvelopeAndNonObjectsAreNoReport() {
        #expect(DoctorReport.decode(Data(#"{"ok": false, "error": {"code": "unavailable", "message": "app not running"}}"#.utf8)) == nil)
        #expect(DoctorReport.decode(Data("[1, 2]".utf8)) == nil)
        #expect(DoctorReport.decode(Data("not json".utf8)) == nil)
        #expect(DiagnosticsPageModel.message(Data(#"{"ok": false, "error": {"code": "unavailable", "message": "app not running"}}"#.utf8)) == "app not running")
    }

    @Test func stackShowsTheFirstFourFrames() {
        #expect(DiagnosticsPageView.stackText(["a", "b", "c", "d", "e"]) == "a\nb\nc\nd\n…")
        #expect(DiagnosticsPageView.stackText(["a"]) == "a")
        #expect(DiagnosticsPageView.percent(0.314) == "31.4%")
        #expect(DiagnosticsPageView.ms(812.5) == "812 ms" || DiagnosticsPageView.ms(812.5) == "813 ms")
    }

    /// Runs only while seen: a refresh is `doctor --json`, hiding stops the loop, and a failed run
    /// shows the CLI's message.
    @Test func modelPollsOnlyWhileVisible() async throws {
        let runs = Runs()
        let model = DiagnosticsPageModel(cli: { URL(fileURLWithPath: "/bin/cmux") }, environment: { [:] },
                                         run: { _, arguments, _ in await runs.record(arguments); return (0, Self.sample, Data()) },
                                         sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        #expect(!model.isPolling)
        model.setVisible(true)
        #expect(model.isPolling)
        for _ in 0..<200 where await runs.all.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await runs.all == [["doctor", "--json"]])
        if case .report(let report) = model.state { #expect(report.schema == "cmux.doctor/1") } else { Issue.record("no report: \(model.state)") }
        model.setVisible(false)
        #expect(!model.isPolling)

        let failing = DiagnosticsPageModel(cli: { URL(fileURLWithPath: "/bin/cmux") }, environment: { [:] },
                                           run: { _, _, _ in (1, Data(), Data("error: app not running\nmore".utf8)) })
        await failing.refresh()
        #expect(failing.state == .failed("error: app not running"))
        #expect(!failing.isPolling)

        let missing = DiagnosticsPageModel(cli: { nil }, environment: { [:] }, run: { _, _, _ in (0, Data(), Data()) })
        await missing.refresh()
        #expect(missing.state == .failed(DiagnosticsStrings.noCLI))
    }

    @Test func actionsRunTheTextReportAndTheBundle() async {
        let runs = Runs()
        let model = DiagnosticsPageModel(cli: { URL(fileURLWithPath: "/bin/cmux") }, environment: { [:] },
                                         run: { _, arguments, _ in await runs.record(arguments); return (0, Data("table".utf8), Data()) })
        #expect(await model.reportText() == .success("table"))
        _ = await model.saveBundle(to: URL(fileURLWithPath: "/tmp/b.json"))
        #expect(await runs.all == [["doctor"], ["doctor", "--bundle", "/tmp/b.json"]])
    }

    actor Runs {
        private(set) var all: [[String]] = []
        func record(_ arguments: [String]) { all.append(arguments) }
    }
}
