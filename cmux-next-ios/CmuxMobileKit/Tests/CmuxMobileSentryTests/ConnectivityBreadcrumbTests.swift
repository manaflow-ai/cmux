import CmuxConnectivityTelemetry
import CmuxSentryReporting
import Foundation
import Testing

@testable import CmuxMobileSentry

@Suite struct ConnectivityBreadcrumbTests {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(
        audience: ConnectivityAudience = .everyone,
        name: String = "dial_failed",
        outcome: ConnectivityEvent.Outcome = .failure,
        fields: [String: ConnectivityEvent.Value] = [:],
        detail: String? = nil,
        sampleRate: Int = 1,
        droppedBefore: Int = 0
    ) -> ConnectivityRecord {
        ConnectivityRecord(date: date, audience: audience, area: .link, name: name, outcome: outcome, fields: fields,
                           detail: detail, sampleRate: sampleRate, droppedBefore: droppedBefore)
    }

    @Test func aRecordBecomesAKeyAnOutcomeAndItsFixedFields() throws {
        let crumb = try #require(ConnectivityBreadcrumb.make(from: record(fields: [
            "transport": .code("wireguard"), "attempt": .number(3), "ttu_ms": .number(812.5), "relay_only": .flag(true),
        ])))
        #expect(crumb.message == "link.dial_failed failure")
        #expect(crumb.level == .error)
        #expect(crumb.timestamp == date)
        #expect(crumb.data == ["transport": "wireguard", "attempt": "3", "ttu_ms": "812.5", "relay_only": "true"])
    }

    @Test func successAndInfoAreInfoLevel() throws {
        #expect(try #require(ConnectivityBreadcrumb.make(from: record(name: "up", outcome: .success))).level == .info)
        #expect(try #require(ConnectivityBreadcrumb.make(from: record(name: "up", outcome: .info))).level == .info)
    }

    @Test func everyonesBreadcrumbNeverCarriesFreeText() throws {
        // A record built by the recorder has none of these; a hand-made one must not get through either.
        let crumb = try #require(ConnectivityBreadcrumb.make(from: record(
            fields: [
                "error": .text("udp 100.70.1.2:4101 refused for aziz@manaflow.ai"),
                "transport": .code("Connection to Azizs-MacBook-Pro.local failed"),
                "Bad Key": .code("wireguard"),
                "path": .code("/Users/alice/secret"),
            ],
            detail: "LinkError(code: offline, peer: abc123)"
        )))
        let all = crumb.data.merging(["message": crumb.message]) { $0 + $1 }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        for leaked in ["100.70", "aziz", "MacBook", "Bad Key", "alice", "LinkError", "abc123", "refused"] {
            #expect(!all.contains(leaked), "\(leaked) reached everyone's breadcrumb")
        }
        #expect(crumb.data["transport"] == "other")
        #expect(crumb.data["path"] == "other")
        #expect(crumb.data["error"] == nil)
        #expect(crumb.data["detail"] == nil)
    }

    @Test(arguments: ["Dial Failed", "dial failed", "dial/failed", "", "a very long name that is certainly not one fixed word at all"])
    func aNameThatIsNotAFixedWordDropsTheBreadcrumb(name: String) {
        #expect(ConnectivityBreadcrumb.make(from: record(name: name)) == nil)
    }

    @Test func theTeamsBreadcrumbKeepsItsTextAndDetailCut() throws {
        let long = String(repeating: "x", count: 500)
        let crumb = try #require(ConnectivityBreadcrumb.make(from: record(
            audience: .team,
            fields: ["error": .text("udp 100.70.1.2:4101 refused"), "attempt": .number(1)],
            detail: long
        )))
        #expect(crumb.data["error"] == "udp 100.70.1.2:4101 refused")
        #expect(crumb.data["detail"]?.count == MobileSentryEventGate.maxDetailLength)
        #expect(crumb.data["attempt"] == "1")
    }

    @Test func samplingAndDropsAreCarriedAsNumbers() throws {
        let crumb = try #require(ConnectivityBreadcrumb.make(from: record(sampleRate: 10, droppedBefore: 4)))
        #expect(crumb.data["sample_rate"] == "10")
        #expect(crumb.data["dropped_before"] == "4")
    }

    @Test func awkwardNumbersStayNumbers() throws {
        let crumb = try #require(ConnectivityBreadcrumb.make(from: record(fields: [
            "nan": .number(.nan), "inf": .number(.infinity), "big": .number(1e300), "neg": .number(-2),
        ])))
        #expect(crumb.data["nan"] == "0")
        #expect(crumb.data["inf"] == "0")
        #expect(crumb.data["neg"] == "-2")
        #expect(crumb.data["big"] != nil)
    }

    @Test func atMostMaxFieldsAreKept() throws {
        var fields: [String: ConnectivityEvent.Value] = [:]
        for index in 0..<100 { fields[String(format: "f%03d", index)] = .number(Double(index)) }
        let crumb = try #require(ConnectivityBreadcrumb.make(from: record(fields: fields)))
        #expect(crumb.data.count == ConnectivityBreadcrumb.maxFields)
    }
}
