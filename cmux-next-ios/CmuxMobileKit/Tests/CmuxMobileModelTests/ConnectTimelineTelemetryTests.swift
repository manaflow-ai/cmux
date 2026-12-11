import CmuxTelemetryUplink
import Foundation
#if canImport(os)
import os
#endif
import Testing
@testable import CmuxMobileModel

/// A scripted launch or foreground: the steps `ConnectTimeline` marks become `ttu` samples and one
/// `launch` record per attempt (docs/OBSERVABILITY.md).
@Suite struct ConnectTimelineTelemetryTests {
    private final class Script: Sendable {
        private let seconds = OSAllocatedUnfairLock(initialState: 5_000.0)
        private let held = OSAllocatedUnfairLock(initialState: [TelemetryRecord]())
        let clock: ForegroundClock
        let recorder: LatencyRecorder
        let timeline: ConnectTimeline

        var launches: [TelemetryRecord] { held.withLock { $0 }.filter { $0.kind == .launch } }
        var windows: [TelemetryRecord] { held.withLock { $0 }.filter { $0.kind == .latencyWindow } }

        init(team: Bool = false) {
            let seconds = seconds
            let held = held
            let clock = ForegroundClock(now: { seconds.withLock { $0 } })
            self.clock = clock
            let submit: @Sendable (TelemetryRecord) -> Void = { record in held.withLock { $0.append(record) } }
            recorder = LatencyRecorder(clock: clock, submit: submit, observesClock: false)
            timeline = ConnectTimeline(processStart: Date(), clock: clock, recorder: recorder, submit: submit, team: { team })
        }

        func advance(_ by: TimeInterval) { seconds.withLock { $0 += by } }

        /// The `ttu` windows this script produced, by op and population.
        func ttu(_ op: String, _ population: String) -> TelemetryRecord? {
            recorder.flush()
            return windows.first { $0.code("surface") == "ttu" && $0.code("op") == op && $0.code("population") == population }
        }
    }

    @Test func aColdLaunchRecordsItsStepsAndOneLaunchRecord() throws {
        let script = Script()
        script.timeline.updateLaunchFacts {
            $0.signedIn = true
            $0.pairedMacs = 2
            $0.transport = .webrtc
            $0.path = .direct
        }
        script.recorder.network = .wifi
        script.advance(1.2)
        script.timeline.mark("link_connected")
        script.advance(0.3)
        script.timeline.mark("workspace_row_live")

        let launch = try #require(script.launches.first)
        #expect(script.launches.count == 1)
        #expect(launch.code("population") == "cold")
        #expect(launch.flag("reached_usable") == true)
        #expect(launch.flag("signed_in") == true)
        #expect(launch.number("paired_macs") == 2)
        #expect(launch.number("ttu_ms").map { (1_490...1_510).contains($0) } == true)
        #expect(launch.code("transport") == "webrtc")
        #expect(launch.code("path") == "direct")
        #expect(launch.code("network") == "wifi")

        let usable = try #require(script.ttu("usable", "cold"))
        #expect(usable.histogram("latency_ms")?.quantile(0.5) == 2_000)
        #expect(usable.code("transport") == "webrtc")
        #expect(script.ttu("link_connected", "cold") != nil)
        // The warm and foreground histograms are not touched by a cold launch.
        #expect(script.ttu("usable", "warm") == nil)
        #expect(script.ttu("usable", "foreground") == nil)
    }

    @Test func theDaemonStepsGoOnlyInsideTheTeamGate() {
        for team in [false, true] {
            let script = Script(team: team)
            script.advance(1.2)
            script.timeline.mark("link_connected")
            script.advance(0.1)
            script.timeline.mark("daemon_channel_open")
            script.advance(0.1)
            script.timeline.mark("first_daemon_response")
            #expect(script.ttu("link_connected", "cold") != nil)
            #expect((script.ttu("daemon_channel_open", "cold") != nil) == team)
            #expect((script.ttu("first_daemon_response", "cold") != nil) == team)
        }
    }

    @Test func aLaunchWithTheSavedListIsWarmAndKeepsItsCachedRowsStep() throws {
        let script = Script()
        script.advance(0.05)
        script.timeline.mark("snapshot_restored")
        script.advance(0.4)
        script.timeline.mark("workspace_row_cached")
        script.advance(2.0)
        script.timeline.mark("workspace_row_live")

        #expect(script.launches.first?.code("population") == "warm")
        #expect(script.ttu("cached_rows", "warm")?.histogram("latency_ms")?.quantile(0.5) == 500)
        #expect(script.ttu("usable", "warm")?.histogram("latency_ms")?.quantile(0.5) == 5_000)
    }

    @Test func eachStepCountsOncePerAttemptAndNothingAfterUsable() throws {
        let script = Script()
        script.advance(1)
        script.timeline.mark("workspace_row_live")
        script.timeline.mark("workspace_row_live")
        script.advance(1)
        script.timeline.mark("link_connected")
        script.timeline.mark("workspace_row_cached")

        #expect(script.launches.count == 1)
        #expect(script.ttu("usable", "cold")?.number("count") == 1)
        #expect(script.ttu("link_connected", "cold") == nil)
        #expect(script.ttu("cached_rows", "cold") == nil)
    }

    @Test func aForegroundWithALiveLinkIsUsableWhenItAnswers() throws {
        let script = Script()
        script.advance(2)
        script.timeline.mark("workspace_row_live")
        script.clock.enterBackground()
        script.advance(3_600)
        // The app comes back: its own begin tells the clock first.
        script.timeline.begin("foreground")
        script.advance(0.03)
        script.timeline.mark("link_alive")

        let foreground = try #require(script.launches.last)
        #expect(script.launches.count == 2)
        #expect(foreground.code("population") == "foreground")
        #expect(foreground.flag("reached_usable") == true)
        #expect(foreground.number("ttu_ms") == 30)
        #expect(script.ttu("usable", "foreground")?.histogram("latency_ms")?.quantile(0.5) == 50)
    }

    @Test func aLaunchDoesNotCountALinkAnswerAsUsable() {
        let script = Script()
        script.advance(1)
        script.timeline.mark("link_alive")
        script.timeline.mark("workspaces_live")
        #expect(script.launches.isEmpty)
        #expect(script.ttu("usable", "cold") == nil)
    }

    @Test func aForegroundAfterARedialIsUsableWhenTheLiveTreeArrives() throws {
        let script = Script()
        script.clock.enterBackground()
        script.advance(600)
        script.timeline.begin("foreground")
        script.advance(0.8)
        script.timeline.mark("link_connected")
        script.advance(0.3)
        script.timeline.mark("workspaces_live")
        #expect(script.launches.last?.number("ttu_ms") == 1_100)
        #expect(script.ttu("link_connected", "foreground")?.histogram("latency_ms")?.quantile(0.5) == 1_000)
    }

    @Test func leavingTheFrontBeforeUsableSendsAnUnreachedLaunchAndNoLaterSteps() throws {
        let script = Script()
        script.advance(1)
        script.timeline.mark("link_connected")
        script.advance(0.5)
        script.clock.enterBackground()

        let launch = try #require(script.launches.first)
        #expect(launch.flag("reached_usable") == false)
        #expect(launch.number("ttu_ms") == nil)
        #expect(launch.code("population") == "cold")
        #expect(launch.flag("signed_in") == false)

        // A step marked while suspended, or after return without a new attempt, is nothing.
        script.advance(7_200)
        script.timeline.mark("workspace_row_live")
        script.clock.enterForeground()
        script.advance(1)
        script.timeline.mark("workspaces_live")
        #expect(script.launches.count == 1)
        #expect(script.ttu("usable", "cold") == nil)
    }

    @Test func aNewAttemptEndsTheOneBeforeItOnce() {
        let script = Script()
        script.advance(8)
        script.timeline.begin("foreground")
        #expect(script.launches.count == 1)
        #expect(script.launches.first?.flag("reached_usable") == false)
        script.advance(1)
        script.timeline.mark("workspace_row_live")
        #expect(script.launches.count == 2)
        script.timeline.begin("foreground")
        script.timeline.begin("foreground")
        // The second began with the usable one finished (nothing to send), the third with one marked nothing.
        #expect(script.launches.count == 3)
    }

    @Test func aStepMarkedAfterTheAppLeftTheFrontIsNotATimeToUsable() throws {
        let script = Script()
        // The usable mark arrives after an hour in the background: the background entry closed the
        // attempt, so a time that spans the suspension is neither a sample nor a usable launch.
        script.advance(1)
        script.clock.enterBackground()
        script.advance(3_600)
        script.timeline.mark("workspace_row_live")
        #expect(script.launches.allSatisfy { $0.flag("reached_usable") == false })
        #expect(script.ttu("usable", "cold") == nil)
    }

    @Test func everyKeyAndCodeEmittedIsInTheCatalogs() throws {
        let script = Script()
        script.timeline.updateLaunchFacts {
            $0.signedIn = true
            $0.pairedMacs = 500
            $0.transport = .tailscale
            $0.path = .turnTLS
        }
        script.recorder.network = .cellular
        script.advance(700_000)
        script.timeline.mark("workspace_row_live")
        script.timeline.begin("foreground")
        script.advance(1)
        script.timeline.mark("link_alive")
        script.recorder.flush()

        let launchCatalog = try ModelCatalog.load("launch")
        let latencyCatalog = try ModelCatalog.load("latency_window")
        #expect(script.launches.count == 2)
        for record in script.launches { #expect(launchCatalog.violations(record).isEmpty, "\(launchCatalog.violations(record))") }
        #expect(!script.windows.isEmpty)
        for record in script.windows { #expect(latencyCatalog.violations(record).isEmpty, "\(latencyCatalog.violations(record))") }
        // Values the catalog caps: ttu_ms at 10 minutes, paired_macs at 100.
        #expect(script.launches.first?.number("ttu_ms") == 600_000)
        #expect(script.launches.first?.number("paired_macs") == 100)
    }
}

private extension TelemetryRecord {
    func code(_ key: String) -> String? {
        if case .code(let value)? = fields[key] { return value }
        return nil
    }
    func number(_ key: String) -> Double? {
        if case .number(let value)? = fields[key] { return value }
        return nil
    }
    func flag(_ key: String) -> Bool? {
        if case .flag(let value)? = fields[key] { return value }
        return nil
    }
    func histogram(_ key: String) -> LogHistogram? {
        if case .histogram(let value)? = fields[key] { return value }
        return nil
    }
}

/// A kind's field catalog under `cmux-next-ios/contract/telemetry`.
private struct ModelCatalog {
    struct Field: Decodable {
        var type: String
        var values: [String]?
        var max: Double?
    }
    var fields: [String: Field]

    static func load(_ kind: String, file: StaticString = #filePath) throws -> ModelCatalog {
        // .../cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileModelTests/<file>
        var url = URL(fileURLWithPath: "\(file)")
        for _ in 0..<4 { url.deleteLastPathComponent() }
        url.append(path: "contract/telemetry/\(kind).json")
        struct File: Decodable { var fields: [String: Field] }
        return ModelCatalog(fields: try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).fields)
    }

    func violations(_ record: TelemetryRecord) -> [String] {
        var found: [String] = []
        for (key, value) in record.fields {
            guard let field = fields[key] else {
                found.append("unknown key \(key)")
                continue
            }
            switch (field.type, value) {
            case ("code", .code(let code)):
                if let allowed = field.values, !allowed.contains(code) { found.append("\(key)=\(code) not in \(allowed)") }
            case ("number", .number(let number)):
                if let max = field.max, number > max { found.append("\(key)=\(number) above \(max)") }
            case ("flag", .flag), ("histogram", .histogram):
                break
            default:
                found.append("\(key) has the wrong type for \(field.type)")
            }
        }
        return found
    }
}
