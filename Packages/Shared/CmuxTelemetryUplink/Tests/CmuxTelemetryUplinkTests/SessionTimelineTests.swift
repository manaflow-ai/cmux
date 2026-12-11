import Foundation
import os
import Testing
@testable import CmuxTelemetryUplink

/// Collects what a timeline hands the uplink.
private final class Collector: TelemetrySubmitting, @unchecked Sendable {
    // lint:allow lock - test double; the region never suspends.
    private let records = OSAllocatedUnfairLock(initialState: [TelemetryRecord]())
    func submit(_ record: TelemetryRecord) { records.withLock { $0.append(record) } }
    var all: [TelemetryRecord] { records.withLock { $0 } }
}

private func timeline(file: URL? = nil, limits: SessionTimeline.Limits = .init(), grant: SessionTimeline.Grant = .granted,
                      now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_800_000_000) }) -> (SessionTimeline, Collector) {
    let collector = Collector()
    let timeline = SessionTimeline(launch: "testlaunch", now: now)
    timeline.configure(file: file, uplink: collector, limits: limits)
    timeline.setGrant(grant)
    return (timeline, collector)
}

@Suite struct SessionTimelineTests {
    // MARK: The gate

    @Test func recordsNothingUntilTheServiceGrantsIt() {
        for grant in [SessionTimeline.Grant.unknown, .denied] {
            let (timeline, collector) = timeline(grant: grant)
            timeline.emit(.link, "up", numbers: ["ms": 12])
            timeline.count(service: "terminal", bytesIn: 100)
            #expect(!timeline.isOn)
            #expect(timeline.snapshot().isEmpty)
            #expect(collector.all.isEmpty)
        }
    }

    @Test func theSwitchTurnsItOffAndDeletesWhatWasKept() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("timeline-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let (timeline, collector) = timeline(file: file)
        timeline.emit(.link, "up")
        timeline.persist()
        #expect(FileManager.default.fileExists(atPath: file.path))
        timeline.setSwitch(on: false)
        #expect(!timeline.isOn)
        #expect(timeline.snapshot().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let sent = collector.all.count
        timeline.emit(.link, "down")
        #expect(collector.all.count == sent)
        timeline.setSwitch(on: true)
        #expect(timeline.snapshot().map(\.name) == ["timeline_on"])
    }

    @Test func aDeniedAccountDeletesAGrantedAccountsRing() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("timeline-\(UUID().uuidString).json")
        let (timeline, _) = timeline(file: file)
        timeline.emit(.app, "launch")
        timeline.persist()
        timeline.setGrant(.denied)
        #expect(timeline.snapshot().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Content

    @Test func onlyCatalogKeysAndFixedWordsLeave() throws {
        let (timeline, collector) = timeline()
        timeline.setContext(["peer": .hash("phone-1")])
        let typed = "My Workspace /Users/me/secret"
        timeline.emit(.channel, .id(typed), codes: [
            "service": .id("daemon"), "path": .id("TurnTls"), "reason": .reason(typed), "error_code": .id(typed),
            "op": .id("workspace.list"), "workspace_name": "secret", "network": "5G",
        ], numbers: ["ms": 41, "title": 3, "bytes": -1, "rtt_ms": .infinity], flags: ["ok": true, "secret": true])
        let record = try #require(collector.all.last)
        #expect(record.kind == .timelineEvent)
        // Text has no way in: an identifier that is not one is `other`, a reason is classified.
        #expect(record.fields["name"] == .code("other"))
        #expect(record.fields["reason"] == .code("other"))
        #expect(record.fields["error_code"] == .code("other"))
        #expect(record.fields["op"] == .code("workspace_list"))
        #expect(record.fields["path"] == .code("turn_tls"))
        #expect(record.fields["network"] == .code("other"))
        #expect(record.fields["workspace_name"] == nil)
        #expect(record.fields["title"] == nil)
        #expect(record.fields["bytes"] == nil)
        #expect(record.fields["rtt_ms"] == nil)
        #expect(record.fields["secret"] == nil)
        #expect(record.fields["ok"] == .flag(true))
        #expect(record.fields["side"] == .code("phone"))
        #expect(record.fields["peer"] == .code(TimelineVocabulary.hash("phone-1")))
        let known = TimelineVocabulary.codeKeys.union(TimelineVocabulary.numberKeys).union(TimelineVocabulary.flagKeys)
        #expect(Set(record.fields.keys).isSubset(of: known))
        for (_, field) in record.fields {
            if case .code(let word) = field {
                #expect(word.count <= 40)
                #expect(word.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_") })
            }
        }
    }

    @Test func aReasonIsClassifiedAndItsTextIsNotKept() {
        #expect(TimelineVocabulary.reason("signaling keepalive timed out") == "keepalive_timeout")
        #expect(TimelineVocabulary.reason("connection closed by peer 10.0.0.7:4433") == "peer_closed")
        #expect(TimelineVocabulary.reason("TURN stream lost") == "turn_lost")
        #expect(TimelineVocabulary.reason("could not read /Users/me/project/notes.md") == "other")
        #expect(TimelineVocabulary.reason("") == "none")
    }

    @Test func theVocabularyIsTheCatalog() throws {
        struct TimelineCatalog: Decodable {
            struct Spec: Decodable {
                var type: String
                var values: [String]?
            }
            var kind: String
            var fields: [String: Spec]
        }
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        url.append(path: "cmux-next-ios/contract/telemetry/timeline_event.json")
        let catalog = try JSONDecoder().decode(TimelineCatalog.self, from: Data(contentsOf: url))
        #expect(catalog.kind == TelemetryRecord.Kind.timelineEvent.rawValue)
        func keys(_ type: String) -> Set<String> { Set(catalog.fields.filter { $0.value.type == type }.keys) }
        #expect(keys("code") == TimelineVocabulary.codeKeys)
        #expect(keys("number") == TimelineVocabulary.numberKeys)
        #expect(keys("flag") == TimelineVocabulary.flagKeys)
        // Free text and histograms have no place in a timeline event.
        #expect(Set(catalog.fields.values.map(\.type)).isSubset(of: ["code", "number", "flag"]))
        #expect(Set(try #require(catalog.fields["area"]?.values)) == Set(SessionTimeline.Area.allCases.map(\.rawValue)))
        for (key, list) in TimelineVocabulary.closed {
            #expect(Set(try #require(catalog.fields[key]?.values)) == list.values, "closed list of \(key)")
        }
    }

    @Test func theHashIsSHA256WithThePrefixAndJoinsBothEnds() {
        // SHA-256("abc"), FIPS 180-4.
        let abc = SHA256Lite.digest(Array("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(abc == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        // The same value cmux-mobile-host's `timeline::hash("phone-1")` test pins.
        #expect(TimelineVocabulary.hash("phone-1") == "8e8f00db2793d328")
        #expect(TimelineVocabulary.hash("phone-1").count == 16)
        #expect(TimelineVocabulary.hash("phone-1") != TimelineVocabulary.hash("phone-2"))
        #expect(TimelineVocabulary.trace(phone: "p", mac: "m") == TimelineVocabulary.hash("p|m"))
    }

    // MARK: Ring and budget

    @Test func theRingKeepsTheNewestAndSurvivesARelaunch() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("timeline-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        var limits = SessionTimeline.Limits()
        limits.ringEvents = 300
        limits.persistEvery = 1_000_000
        let (first, _) = timeline(file: file, limits: limits)
        for index in 0..<1_000 { first.emit(.request, "done", numbers: ["ms": Double(index)]) }
        first.persist()
        let kept = first.snapshot()
        #expect(kept.count <= 300 + 256)
        #expect(kept.last?.numbers["ms"] == 999)

        let (second, _) = timeline(file: file, limits: limits)
        let events = second.snapshot()
        // The 300 kept, then this launch's own two (`timeline_on`, `launch`).
        #expect(events.count == 302)
        #expect(events.first?.numbers["ms"] == 700)
        #expect(events.suffix(2).map(\.name) == ["timeline_on", "launch"])
    }

    @Test func theDailyBudgetStopsSendingButNotTheRing() {
        var limits = SessionTimeline.Limits()
        limits.dailyUploadBytes = 4_000
        let (timeline, collector) = timeline(limits: limits)
        for _ in 0..<200 { timeline.emit(.link, "rtt", numbers: ["rtt_ms": 40]) }
        let status = timeline.status()
        #expect(status.uploadedBytesToday <= 4_000)
        #expect(status.withheldToday > 0)
        #expect(timeline.snapshot().count >= 200)
        let sent = collector.all
        #expect(sent.count < 40)
        #expect(sent.filter { $0.fields["name"] == .code("budget_used") }.count == 1)
    }

    @Test func highVolumeEventsStopAtEightyPercentOfTheBudget() {
        var limits = SessionTimeline.Limits()
        limits.dailyUploadBytes = 10_000
        let (timeline, collector) = timeline(limits: limits)
        for _ in 0..<200 { timeline.emit(.request, "done", numbers: ["ms": 3], volume: .high) }
        let highBytes = timeline.status().uploadedBytesToday
        #expect(highBytes <= 8_500)
        timeline.emit(.link, "down", codes: ["reason": "timeout"])
        #expect(collector.all.last?.fields["name"] == .code("down"))
    }

    @Test func aBurstIsCountedNotKept() {
        var limits = SessionTimeline.Limits()
        limits.burstPerTenSeconds = 50
        let (timeline, _) = timeline(limits: limits)
        for _ in 0..<500 { timeline.emit(.request, "done") }
        #expect(timeline.snapshot().count == 50)
        #expect(timeline.status().dropped == 452)
    }

    // MARK: Traffic

    @Test func trafficBecomesOneEventPerServicePerWindow() throws {
        let time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let (timeline, collector) = timeline(now: { time.withLock { $0 } })
        timeline.count(service: "chat", bytesIn: 1_000, bytesOut: 10)
        timeline.count(service: "daemon", bytesIn: 50)
        timeline.count(service: "chat", bytesIn: 500)
        #expect(collector.all.filter { $0.fields["area"] == .code("traffic") }.isEmpty)
        time.withLock { $0 = $0.addingTimeInterval(10) }
        timeline.count(service: "idle")
        let windows = collector.all.filter { $0.fields["area"] == .code("traffic") }
        #expect(windows.count == 2)
        let chat = try #require(windows.first { $0.fields["service"] == .code("chat") })
        #expect(chat.fields["bytes_in"] == .number(1_500))
        #expect(chat.fields["bytes_out"] == .number(10))
        #expect(chat.fields["ms"] == .number(10_000))
    }

    /// The cost on the caller: one lock, no I/O. Printed for the report; the bound is loose on purpose.
    @Test func emittingCostsMicroseconds() {
        var limits = SessionTimeline.Limits()
        limits.burstPerTenSeconds = .max
        limits.persistEvery = .max
        limits.dailyUploadBytes = .max
        let (timeline, _) = timeline(limits: limits)
        let codes: [String: TimelineWord] = ["service": "daemon", "op": .id("workspace.list"), "mac": .hash("mac-1"), "trace": .hash("p|m")]
        let clock = ContinuousClock()
        let count = 20_000
        let spent = clock.measure {
            for index in 0..<count {
                timeline.emit(.request, "done", codes: codes, numbers: ["ms": Double(index), "bytes": 512, "queued_ms": 1], flags: ["ok": true])
            }
        }
        let each = Double(spent.components.attoseconds) / 1e12 / Double(count) + Double(spent.components.seconds) * 1e6 / Double(count)
        print("TIMELINE_EMIT_MICROSECONDS_EACH=\(String(format: "%.2f", each)) over \(count) events")
        #expect(each < 200)
        let off = SessionTimeline(launch: "off")
        let idle = clock.measure { for _ in 0..<count { off.emit(.request, "done", codes: codes, numbers: ["ms": 1]) } }
        let idleEach = Double(idle.components.attoseconds) / 1e12 / Double(count) + Double(idle.components.seconds) * 1e6 / Double(count)
        print("TIMELINE_EMIT_OFF_MICROSECONDS_EACH=\(String(format: "%.3f", idleEach))")
    }

    @Test func eventsCarrySequenceAndMonotonicTime() {
        let (timeline, _) = timeline()
        timeline.emit(.app, "launch")
        timeline.emit(.app, "foreground")
        let events = timeline.snapshot()
        #expect(events.map(\.name) == ["timeline_on", "launch", "launch", "foreground"])
        #expect(events.map(\.seq) == [1, 2, 3, 4])
        #expect(events[1].tMs <= events[3].tMs)
        #expect(events.allSatisfy { $0.launch == "testlaunch" })
        #expect(String(decoding: timeline.exportJSONLines(), as: UTF8.self).split(separator: "\n").count == 4)
    }
}
