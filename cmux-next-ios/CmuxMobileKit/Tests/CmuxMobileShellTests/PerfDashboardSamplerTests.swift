#if os(iOS) && DEBUG  // The live performance dashboard's sampler exists only in DEBUG and Demo builds of the iPhone app.
import CmuxEgress
import CmuxMobileModel
import Darwin
import Foundation
import Network
import os
import Testing
@testable import CmuxMobileShell

/// Aziz, 2026-12-06: "can you resolve the crashing it was causing in the app while enabling us to use it
/// for analysis?" The Perf Dashboard switch ended the app, so it stayed off and the dashboard on the Mac
/// never received a sample. These run the sampler as the app does (the `perf.dashboard` switches, read
/// from the app's defaults) against a collector on this iPhone's loopback, over real HTTP.
@MainActor @Suite(.serialized) struct PerfDashboardSamplerTests {
    /// A collector as `scripts/perf-dashboard.py` is one: takes `POST /ingest`, answers 200.
    final class Collector: Sendable {
        struct Seen: Sendable {
            var posts = 0
            var samples: [[String: any Sendable]] = []
            var device: [String: String] = [:]
            var events: [String] = []
        }

        let listener: NWListener
        private let queue = DispatchQueue(label: "perf-dashboard-test-collector")
        private let seen = OSAllocatedUnfairLock(initialState: Seen())

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return connection.cancel() }
                connection.start(queue: self.queue)
                self.read(connection, Data())
            }
            listener.start(queue: queue)
        }

        var port: Int { Int(listener.port?.rawValue ?? 0) }
        var posts: Int { seen.withLock { $0.posts } }
        var sampleCount: Int { seen.withLock { $0.samples.count } }
        var snapshot: Seen { seen.withLock { $0 } }

        private func read(_ connection: NWConnection, _ soFar: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
                guard let self else { return connection.cancel() }
                var all = soFar
                if let data { all.append(data) }
                if let body = Self.body(of: all) {
                    self.take(body)
                    let answer = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}".utf8)
                    connection.send(content: answer, completion: .contentProcessed { _ in connection.cancel() })
                } else if done || error != nil {
                    connection.cancel()
                } else {
                    self.read(connection, all)
                }
            }
        }

        /// The request's body once all of it (by `Content-Length`) has arrived.
        private static func body(of request: Data) -> Data? {
            guard let head = request.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let lines = String(decoding: request[..<head.lowerBound], as: UTF8.self).split(separator: "\r\n")
            guard lines.first?.hasPrefix("POST /ingest") == true else { return nil }
            let length = lines.compactMap { line -> Int? in
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
                return Int(parts[1].trimmingCharacters(in: .whitespaces))
            }.first ?? 0
            let body = request[head.upperBound...]
            return body.count >= length ? Data(body.prefix(length)) : nil
        }

        private func take(_ body: Data) {
            let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let device = (object["device"] as? [String: String]) ?? [:]
            let samples = (object["samples"] as? [[String: Any]]) ?? []
            var kept: [[String: any Sendable]] = []
            var events: [String] = []
            for sample in samples {
                let memory = (sample["mem"] as? [String: Any])?["footprintMB"] as? Double ?? 0
                let threads = (sample["cpu"] as? [String: Any])?["threads"] as? Int ?? 0
                let gauges = (sample["gauges"] as? [String: Double]) ?? [:]
                let counts = (sample["counts"] as? [String: Double]) ?? [:]
                let frames = (sample["frames"] as? [String: Any])?.compactMapValues { ($0 as? NSNumber)?.doubleValue } ?? [:]
                var row: [String: any Sendable] = ["footprintMB": memory, "threads": threads, "gauges": gauges, "counts": counts, "frames": frames]
                for group in ["ledger", "holds"] {
                    if let numbers = (sample[group] as? [String: Any])?.compactMapValues({ ($0 as? NSNumber)?.doubleValue }) { row[group] = numbers }
                }
                if let screen = sample["screen"] as? String { row["screen"] = screen }
                // The stalls as the text that was sent: a test reads the names in it.
                if let stalls = sample["stalls"], let text = try? JSONSerialization.data(withJSONObject: stalls) {
                    row["stalls"] = String(decoding: text, as: UTF8.self)
                }
                // Each cause's time and how much of it the thread ran, by name.
                var causes: [String: [Double]] = [:]
                for cause in (sample["causes"] as? [[String: Any]]) ?? [] {
                    guard let name = cause["c"] as? String else { continue }
                    causes[name] = [(cause["ms"] as? NSNumber)?.doubleValue ?? -1, (cause["cpu"] as? NSNumber)?.doubleValue ?? -1]
                }
                if !causes.isEmpty { row["causes"] = causes }
                kept.append(row)
                for event in (sample["events"] as? [[String: Any]]) ?? [] {
                    if let name = event["name"] as? String { events.append(name) }
                }
            }
            let (newSamples, newEvents) = (kept, events)
            seen.withLock { seen in
                seen.posts += 1
                seen.device = device
                seen.samples.append(contentsOf: newSamples)
                seen.events.append(contentsOf: newEvents)
            }
        }
    }

    private static let keys = [DevSwitch.perfDashboard.name, PerfDashboardSampler.hostSwitch, PerfDashboardSampler.portSwitch]
        .map(DevSwitches.key)

    private func until(_ seconds: Double, _ done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(50)) }
    }

    private func set(_ name: String, _ value: String) {
        UserDefaults.standard.set(value, forKey: DevSwitches.key(name))
    }

    /// The switch goes on in a running app: the app stays up and its samples arrive, with the numbers
    /// other code reports; turned off and on again and again it keeps going; off, nothing more is sent.
    @Test func theSwitchOnSendsSamplesToTheCollectorAndOffSendsNoMore() async throws {
        let collector = try Collector()
        defer {
            for key in Self.keys { UserDefaults.standard.removeObject(forKey: key) }
            collector.listener.cancel()
        }
        try await until(5) { collector.port != 0 }
        try #require(collector.port != 0, "the collector listens")

        // The host is set first and the switch second, as the dashboard's two links do.
        set(PerfDashboardSampler.hostSwitch, "127.0.0.1")
        set(PerfDashboardSampler.portSwitch, "\(collector.port)")
        PerfDashboardSampler.shared.startIfRequested()
        #expect(collector.posts == 0, "nothing is sent while the switch is off")
        // One launch's collector from the launch environment (a bench run): on with the switch off, nothing stored.
        #expect(PerfDashboardSampler.ingestURL(environment: [:]) == nil)
        #expect(PerfDashboardSampler.ingestURL(environment: [PerfDashboardSampler.launchVariable: "127.0.0.1:17351"])?.absoluteString
            == "http://127.0.0.1:17351/ingest")
        set(DevSwitch.perfDashboard.name, "on")

        // What the chat reports while it runs, from the main thread and from another one.
        let center = NotificationCenter.default
        center.post(name: Notification.Name("cmux.perf.event"), object: nil, userInfo: ["name": "perf.test", "detail": "phase one"])
        center.post(name: Notification.Name("cmux.perf.gauge"), object: nil, userInfo: ["name": "test.rows", "value": 42.0])
        DispatchQueue.global().async {
            for _ in 0..<50 {
                NotificationCenter.default.post(name: Notification.Name("cmux.perf.count"), object: nil, userInfo: ["name": "test.pages", "by": 1.0])
            }
        }
        center.post(name: UIApplicationMemoryWarning.name, object: nil)

        try await until(30) { collector.sampleCount >= 2 }
        let first = collector.snapshot
        try #require(first.samples.count >= 2, "samples arrive once a second: \(first.samples.count) after 30 s")
        #expect((first.samples[0]["footprintMB"] as? Double ?? 0) > 1, "a sample carries the app's memory")
        #expect((first.samples[0]["threads"] as? Int ?? 0) >= 1, "a sample carries the thread count")
        #expect(first.device["bundle"] != nil, "a post names the build")
        #expect(first.events.contains("perf.start"))
        #expect(first.events.contains("perf.test"), "an event marker posted by other code arrives: \(first.events)")
        #expect(first.events.contains("memory.warning"))
        #expect(first.samples.contains { ($0["gauges"] as? [String: Double])?["test.rows"] == 42 })
        #expect(first.samples.reduce(0.0) { $0 + ((($1["counts"] as? [String: Double])?["test.pages"]) ?? 0) } == 50)

        // Off and on again and again, and the host changed and changed back, at every point of a second.
        for turn in 0..<24 {
            set(DevSwitch.perfDashboard.name, "off")
            try await Task.sleep(for: .milliseconds(20 + turn * 7 % 90))
            set(DevSwitch.perfDashboard.name, "on")
            set(PerfDashboardSampler.hostSwitch, turn % 2 == 0 ? "localhost" : "127.0.0.1")
            try await Task.sleep(for: .milliseconds(30 + turn * 13 % 120))
        }
        set(PerfDashboardSampler.hostSwitch, "127.0.0.1")
        let afterTurns = collector.sampleCount
        try await until(30) { collector.sampleCount >= afterTurns + 2 }
        #expect(collector.sampleCount >= afterTurns + 2, "sampling goes on after the switch was turned off and on")

        // A collector that is gone: the posts fail, the app does not, and they go through again later.
        set(PerfDashboardSampler.portSwitch, "9")
        try await Task.sleep(for: .seconds(3))
        set(PerfDashboardSampler.portSwitch, "\(collector.port)")
        let afterGone = collector.sampleCount
        try await until(30) { collector.sampleCount > afterGone }
        #expect(collector.sampleCount > afterGone, "samples arrive again when the collector is back")

        set(DevSwitch.perfDashboard.name, "off")
        try await Task.sleep(for: .seconds(2))
        let atOff = collector.posts
        try await Task.sleep(for: .seconds(3))
        #expect(collector.posts == atOff, "\(collector.posts - atOff) posts after the switch went off")
    }

    /// A display link called at a steady 30 Hz while it names a 60 Hz target (iOS on a screen where
    /// nothing moves) is not dropping frames: an iPhone 16 Plus's idle seconds read "30 fps of 60, 30
    /// dropped, 500 ms late a second" (2026-12-07). A window at that cadence with one long gap still
    /// reports the gap, and a 60 Hz window with every other frame missed at random still reports drops.
    @Test func aLinkCalledAtASteadyThirtyHertzReportsNoDrops() async throws {
        let collector = try Collector()
        defer { collector.listener.cancel() }
        try await until(5) { collector.port != 0 }
        let url = try #require(URL(string: "http://127.0.0.1:\(collector.port)/ingest"))
        let core = PerfDashboardCore(endpoint: url, mainThread: mach_thread_self(), device: ["bundle": "test"])
        defer { core.shutdown() }
        func window(_ gaps: [Double]) async throws -> [String: Double] {
            let before = collector.sampleCount
            var now = 1000.0
            core.resetFrameClock()
            core.frame(timestamp: now, nominal: 1.0 / 60)
            for gap in gaps {
                now += gap
                core.frame(timestamp: now, nominal: 1.0 / 60)
            }
            core.sample()
            try await until(30) { collector.sampleCount > before }
            return try #require(collector.snapshot.samples.last?["frames"] as? [String: Double])
        }
        _ = try await window(Array(repeating: 1.0 / 60, count: 30))

        let idle = try await window(Array(repeating: 1.0 / 30, count: 30))
        #expect(idle["dropped"] == 0 && idle["hitchMsPerS"] == 0, "a steady 30 Hz link: \(idle)")
        #expect(abs((idle["targetFps"] ?? 0) - 30) < 0.5, "its target is the cadence it kept: \(idle)")

        var stalled = Array(repeating: 1.0 / 30, count: 30)
        stalled[12] = 0.2
        let late = try await window(stalled)
        #expect((late["dropped"] ?? 0) >= 4 && (late["hitchMsPerS"] ?? 0) > 100, "a 200 ms gap at 30 Hz is late: \(late)")

        let halved = try await window((0 ..< 40).map { $0 % 3 == 0 ? 1.0 / 30 : 1.0 / 60 })
        #expect((halved["dropped"] ?? 0) >= 10, "frames missed here and there at 60 Hz are drops: \(halved)")
        #expect(abs((halved["targetFps"] ?? 0) - 60) < 0.5)
    }

    /// A long gap between frames is the main thread's only when its run loop was awake across it, and
    /// a hold of the main thread reaches the collector with the names of what it was running. Five days
    /// of an iPhone 16 Plus's samples (2026-12-06 to 12-11) had 2,095 still seconds that read 300 to
    /// 500 ms late with the main thread at 1 percent, and no sample said what a real stall had run.
    @Test func aSecondSaysWhoseItsLongGapsWereAndWhatHeldTheMainThread() async throws {
        let collector = try Collector()
        defer { collector.listener.cancel() }
        try await until(5) { collector.port != 0 }
        let url = try #require(URL(string: "http://127.0.0.1:\(collector.port)/ingest"))
        let core = PerfDashboardCore(endpoint: url, mainThread: mach_thread_self(), device: ["bundle": "test"])
        defer { core.shutdown() }
        let frame = 1.0 / 60
        var now = 2000.0
        core.resetFrameClock()
        core.frame(timestamp: now, nominal: frame, reading: PerfFrameMeter.Reading(cpuMs: 0, busyMs: 0, tracking: false))
        func tick(_ gap: Double, cpu: Double, busy: Double, tracking: Bool = false) {
            now += gap
            core.frame(timestamp: now, nominal: frame, reading: PerfFrameMeter.Reading(cpuMs: cpu, busyMs: busy, tracking: tracking))
        }
        // Half a second still (the link called at 30 Hz, the thread idle), then a scroll with a frame the
        // thread ran through, a frame it waited through, and a frame of 9 ms of work that came on time.
        for _ in 0..<15 { tick(2 * frame, cpu: 0.2, busy: 0.4) }
        for _ in 0..<20 { tick(frame, cpu: 3, busy: 4, tracking: true) }
        tick(0.120, cpu: 115, busy: 119, tracking: true)
        tick(0.050, cpu: 2, busy: 49, tracking: true)
        tick(frame, cpu: 9, busy: 10, tracking: true)
        let long = PerfStallSampler.Hold(
            ms: 118, cpuMs: 114, parts: [PerfStallSampler.Part(cause: "ChatTranscriptList.reload()", ms: 118, stack: "leaf ← ChatTranscriptList.reload()")],
            roots: [PerfStallSampler.Part(cause: "FrameClock.tick(_:)", ms: 118, stack: "")], endedAt: 1_800_000_000, stacks: 27)
        let short = PerfStallSampler.Hold(ms: 14, cpuMs: 13, parts: [PerfStallSampler.Part(cause: "short()", ms: 14, stack: "short()")],
                                          endedAt: 1_800_000_000.5, stacks: 2)
        core.hold(long, tracking: true, screen: "chat")
        core.hold(short, tracking: false, screen: "chat")
        core.screen("chat", meterMs: 0.1)
        let before = collector.sampleCount
        core.sample()
        try await until(30) { collector.sampleCount > before }
        let sample = try #require(collector.snapshot.samples.last)

        let ledger = try #require(sample["ledger"] as? [String: Double])
        #expect(ledger["frames"] == 38 && ledger["moving"] == 23, "\(ledger)")
        #expect(ledger["slow"] == 15 && ledger["late"] == 2, "the still half second is not late: \(ledger)")
        #expect(abs((ledger["lateMs"] ?? 0) - (120 + 50 - 2 * frame * 1000)) < 0.1, "\(ledger)")
        #expect(ledger["blocked"] == 1, "the frame the thread waited through: \(ledger)")
        #expect(ledger["over8"] == 2 && ledger["over16"] == 1 && ledger["mOver8"] == 2 && ledger["cpuMax"] == 115, "\(ledger)")

        let holds = try #require(sample["holds"] as? [String: Double])
        #expect(holds["n"] == 2 && holds["n25"] == 1 && holds["n100"] == 1 && holds["maxMs"] == 118, "\(holds)")
        #expect(sample["screen"] as? String == "chat")
        // A cause's time is its holds'; the part of it the thread ran is each hold's own share (114 of 118 ms).
        let causes = try #require(sample["causes"] as? [String: [Double]])
        #expect(causes["ChatTranscriptList.reload()"] == [118, 114] && causes["short()"] == [14, 13], "\(causes)")
        let stalls = try #require(sample["stalls"] as? String)
        #expect(stalls.contains("ChatTranscriptList.reload()") && stalls.contains("FrameClock.tick(_:)") && !stalls.contains("short()"),
                "a hold of 25 ms or more goes whole, a shorter one in the sums only: \(stalls)")
    }

    /// A tick the timer had already handed to the queue when the sampler stopped (the switch off, or
    /// the host changed) sends nothing. (It passes on the sampler before the guard too, on the iOS 27.2
    /// simulator: a task made on an ended session fails there, it does not raise.)
    @Test func aTickThatRunsAfterTheSamplerStoppedSendsNothing() async throws {
        let collector = try Collector()
        defer { collector.listener.cancel() }
        try await until(5) { collector.port != 0 }
        let url = try #require(URL(string: "http://127.0.0.1:\(collector.port)/ingest"))
        let core = PerfDashboardCore(endpoint: url, mainThread: mach_thread_self(), device: ["bundle": "test"])
        core.sample()
        try await until(30) { collector.posts == 1 }
        #expect(collector.posts == 1, "a sample is posted while the sampler runs")
        core.shutdown()
        core.sample()
        core.queue.sync { core.sample() }
        try await Task.sleep(for: .seconds(1))
        #expect(collector.posts == 1, "nothing is posted after the sampler stopped")
    }

    /// The collector at this Mac's tailnet address (100.64.0.0/10), as both iPhones were set on
    /// 2026-12-06: URLSession's plain http to it is refused by App Transport Security (-1022), and no
    /// sample arrived. A post to such an address goes over a plain TCP connection.
    @Test func aCollectorAtATailnetAddressIsPostedToOverAPlainConnection() async throws {
        #expect(PerfDashboardPlainPost.isTailnetAddress("100.89.49.105"))
        #expect(PerfDashboardPlainPost.isTailnetAddress("100.64.0.1"))
        for host in ["172.20.21.225", "100.128.0.1", "100.63.255.255", "127.0.0.1", "azizs-macbook-pro", "100.89.49", "100.89.49.105.ts.net"] {
            #expect(!PerfDashboardPlainPost.isTailnetAddress(host), "\(host)")
        }
        let collector = try Collector()
        defer { collector.listener.cancel() }
        try await until(5) { collector.port != 0 }
        let url = try #require(URL(string: "http://127.0.0.1:\(collector.port)/ingest"))
        let core = PerfDashboardCore(endpoint: url, mainThread: mach_thread_self(), device: ["bundle": "test"], plainSocket: true)
        core.event("perf.test", "plain")
        core.queue.sync { core.sample() }
        try await until(30) { collector.posts == 1 }
        let seen = collector.snapshot
        #expect(seen.posts == 1 && seen.samples.count == 1, "the sample arrives over the plain connection")
        #expect(seen.device["bundle"] == "test")
        #expect(seen.events.contains("perf.test"))
        // The collector's 200 was read: the sample is not sent again with the next one.
        try await Task.sleep(for: .milliseconds(300))
        core.queue.sync { core.sample() }
        try await until(30) { collector.posts == 2 }
        #expect(collector.sampleCount == 2, "an answered post is not repeated: \(collector.sampleCount) samples in 2 posts")
        // No collector there: the post fails and the app does not.
        let gone = PerfDashboardCore(endpoint: try #require(URL(string: "http://127.0.0.1:9/ingest")), mainThread: mach_thread_self(),
                                     device: [:], plainSocket: true)
        gone.queue.sync { gone.sample() }
        try await Task.sleep(for: .seconds(1))
        core.shutdown()
        gone.shutdown()
    }

    /// The sampler's session and plain connection go through the egress gate (tests/test_egress_gate.py found
    /// both made by hand, red on feat-cmux-next from #74790 and #76323). A DEBUG build enforces the gate, so
    /// a collector the person names at a public DNS name (no host docs/privacy.md lists; IP literals, `.local`
    /// and `.ts.net` pass as local already) must stay reachable.
    @Test func theCollectorThePersonNamedPassesTheEgressGate() throws {
        let host = "perf-collector-\(UInt32.random(in: 0...UInt32.max)).cmux-egress-test.dev"
        #expect(CmuxEgress.verdict(host) == .unlisted, "a host nobody named is refused in an enforcing build")
        let url = try #require(URL(string: "https://\(host)/ingest"))
        let core = PerfDashboardCore(endpoint: url, mainThread: mach_thread_self(), device: [:])
        defer { core.shutdown() }
        #expect(CmuxEgress.verdict(host) == .named, "the collector's host is let through as one the person named")
    }
}

/// `UIApplication.didReceiveMemoryWarningNotification` without the test target importing UIKit's main-actor names.
private enum UIApplicationMemoryWarning {
    static let name = Notification.Name("UIApplicationDidReceiveMemoryWarningNotification")
}
#endif
