import CmuxConnectivityTelemetry
import CmuxTelemetryUplink
@testable import CmuxMobileLive
import Foundation
import Testing

/// The connectivity records the app keeps become `link_event` telemetry (contract/telemetry/link_event.json),
/// with fixed vocabulary only and no text field, for the team and for everyone.
@Suite struct LinkEventTelemetryTests {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func kept(_ area: ConnectivityEvent.Area = .link, _ name: String = "phase", outcome: ConnectivityEvent.Outcome = .success,
                      audience: ConnectivityAudience = .everyone, fields: [String: ConnectivityEvent.Value] = [:],
                      detail: String? = nil, sampleRate: Int = 1, droppedBefore: Int = 0) -> ConnectivityRecord {
        ConnectivityRecord(date: date, audience: audience, area: area, name: name, outcome: outcome, fields: fields,
                           detail: detail, sampleRate: sampleRate, droppedBefore: droppedBefore)
    }

    /// The catalog's keys, read from the contract file, so a mapped key the catalog lacks fails here before the service refuses it.
    private func catalogKeys() throws -> Set<String> {
        var url = URL(fileURLWithPath: CheckoutPath.of(#filePath))
        while url.pathComponents.count > 1, !FileManager.default.fileExists(atPath: url.appending(path: "contract/telemetry/link_event.json").path) {
            url.deleteLastPathComponent()
        }
        let data = try Data(contentsOf: url.appending(path: "contract/telemetry/link_event.json"))
        let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(try #require(catalog["fields"] as? [String: Any]).keys)
    }

    @Test func mapsTheFixedVocabularyFields() {
        let record = LinkEventTelemetry.record(for: kept(.link, "phase", outcome: .failure, fields: [
            "transport": .code("wireguard"), "attempt": .number(3), "retry_in_ms": .number(30_000), "rtt_ms": .number(88),
            "state": .code("waiting"), "error_code": .safeCode("dial_timeout"), "path": .code("turnTLS"),
        ], sampleRate: 4, droppedBefore: 2))
        #expect(record.kind == .linkEvent)
        #expect(record.at == date)
        #expect(record.fields == [
            "area": .code("link"), "name": .code("phase"), "outcome": .code("failure"), "transport": .code("wireguard"),
            "attempt": .number(3), "retry_in_ms": .number(30_000), "rtt_ms": .number(88), "state": .code("waiting"),
            "error_code": .code("dial_timeout"), "path": .code("turn_tls"), "sample_rate": .number(4), "dropped_before": .number(2),
        ])
    }

    @Test func dropsEveryTextFieldAndTheDetailForTheTeamToo() {
        for audience in ConnectivityAudience.allCases {
            let record = LinkEventTelemetry.record(for: kept(.link, "dial_failed", outcome: .failure, audience: audience, fields: [
                "transport": .code("webrtc"), "error_code": .code("dial_timeout"),
                "mac_id": .text("DEVICE-1234"), "team_id": .text("team-9"), "error_message": .text("could not reach 100.64.1.2"),
                "reason": .text("because"),
            ], detail: "Error Domain=NSURLErrorDomain 10.0.0.5"))
            #expect(record.fields.keys.sorted() == ["area", "error_code", "name", "outcome", "sample_rate", "transport"])
            for value in record.fields.values {
                if case .code(let word) = value { #expect(!word.contains(" ") && !word.contains(".")) }
            }
        }
    }

    @Test func aTextWhereACodeIsExpectedNeverLeaves() {
        let record = LinkEventTelemetry.record(for: kept(.link, "phase", fields: [
            "error_code": .safeCode("could not connect to 10.0.0.2"), "state": .text("free text"), "phase": .code("Not A Word"),
        ]))
        #expect(record.fields["error_code"] == .code("other"))
        #expect(record.fields["state"] == nil)
        #expect(record.fields["phase"] == .code("other"))
    }

    @Test func areasUseTheCatalogWords() {
        let words = ConnectivityEvent.Area.allCases.map { LinkEventTelemetry.record(for: kept($0)).fields["area"] }
        #expect(words == [.code("link"), .code("hub"), .code("pairing"), .code("phone_host"), .code("cloud_link"), .code("network")])
    }

    @Test func transportPathAndNetworkAreNormalisedToTheCatalog() {
        func mapped(_ key: String, _ word: String) -> TelemetryRecord.Field? {
            LinkEventTelemetry.record(for: kept(fields: [key: .code(word)])).fields[key]
        }
        #expect(mapped("transport", "tailnet") == .code("tailscale"))
        #expect(mapped("transport", "webrtc") == .code("webrtc"))
        #expect(mapped("transport", "quic") == .code("unknown"))
        #expect(mapped("path", "httpsRelay") == .code("relay"))
        #expect(mapped("path", "noPath") == .code("unknown"))
        #expect(mapped("path", "direct") == .code("direct"))
        #expect(mapped("network", "wifi") == .code("wifi"))
        #expect(mapped("network", "5g") == .code("other"))
    }

    @Test func aRecordOmitsWhatItDoesNotHave() {
        let record = LinkEventTelemetry.record(for: kept(.hub, "ready"))
        #expect(record.fields.keys.sorted() == ["area", "name", "outcome", "sample_rate"])
        #expect(record.fields["sample_rate"] == .number(1))
    }

    @Test func everyMappedKeyIsInTheCatalog() throws {
        let catalog = try catalogKeys()
        let record = LinkEventTelemetry.record(for: kept(.link, "phase", outcome: .failure, fields: [
            "phase": .code("a"), "state": .code("b"), "error_code": .code("c"), "reason_code": .code("d"), "link_id": .code("e"),
            "attempt": .number(1), "rtt_ms": .number(1), "retry_in_ms": .number(1), "transport": .code("wireguard"),
            "path": .code("direct"), "network": .code("wifi"),
        ], sampleRate: 2, droppedBefore: 1))
        #expect(Set(record.fields.keys).isSubset(of: catalog), "\(Set(record.fields.keys).subtracting(catalog))")
        #expect(record.fields.count == catalog.count)
    }

    @Test func theSinkSubmitsEachKeptRecord() {
        let uplink = TelemetryUplink()
        let sink = LinkEventTelemetry.sink(into: uplink)
        sink(kept(.link, "dial_ok"))
        sink(kept(.link, "dial_failed", outcome: .failure))
        #expect(uplink.drain().map { $0.fields["name"] } == [.code("dial_ok"), .code("dial_failed")])
    }

    @Test func theClientReportsTheBuildAsTheIncidentReporterDoes() {
        let app = ConnectivityIncidentApp(version: "1.2.0", build: "450", config: "AppStore", simulator: false, model: "iPhone17,4", os: "27.2")
        let id = UUID(uuidString: "ABCD1234-0000-4000-8000-000000000001")!
        let client = TelemetryClient.current(app: app, installID: id)
        #expect(client.channel == .production)
        #expect(client.appVersion == "1.2.0" && client.build == "450" && client.model == "iPhone17,4" && client.os == "27.2")
        #expect(client.diagnosticCode == "ABCD-1234")
        #expect(TelemetryClient.current(app: .init(version: "1", build: "1", config: "TestFlight", simulator: false, model: "m", os: "o"), installID: id).channel == .nightly)
        #expect(TelemetryClient.current(app: .init(version: "1", build: "1", config: "Debug", simulator: true, model: "m", os: "o"), installID: id).channel == .dev)
    }
}
