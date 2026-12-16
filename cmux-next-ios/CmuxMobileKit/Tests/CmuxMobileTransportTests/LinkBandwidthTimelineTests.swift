import CmuxTelemetryUplink
import Testing
@testable import CmuxMobileTransport

@Suite struct LinkBandwidthTimelineTests {
    private func window() -> LinkBandwidthWindow {
        LinkBandwidthWindow(
            ms: 10_000, bytesOut: 600_000, bytesIn: 40_000, txKbps: 410, txKbpsP50: 430, txKbpsPeak: 520, txSamples: 8,
            txBusyMs: 9_700, txKbpsSeen: 900, rxKbpsPeak: 60, rxKbpsP50: nil, rttMs: 140, rttVarMs: 30,
            rttMinMs: 120, rttMaxMs: 180, pings: 2, lost: 0, peerWaitMs: nil, gaps: 0,
            verdict: "queue_limited", waited: "input", behind: "bulk",
            lanes: [
                .init(lane: "bulk", ownStream: true, bytesOut: 590_000, bytesIn: 30_000, queuedBytesMax: 262_144,
                      queueAgeMaxMs: 4_800, blockedMs: 9_300),
                .init(lane: "input", ownStream: true, bytesOut: 400, bytesIn: 900, queuedBytesMax: 120,
                      queueAgeMaxMs: 700, blockedMs: 0),
            ]
        )
    }

    @Test func aWindowIsOneLinkStepAndOnePerLaneInCatalogWordsOnly() {
        let network = LinkNetworkWords.Words(network: "cellular", vpn: true, expensive: true, constrained: false, radio: "5g")
        let steps = window().steps(codes: ["peer": .hash("phone"), "transport": .id("wireGuard")], path: "turnTls", network: network)
        #expect(steps.map(\.name.value) == ["link_window", "lane_window", "lane_window"])
        for step in steps {
            #expect(Set(step.codes.keys).isSubset(of: TimelineVocabulary.codeKeys))
            #expect(Set(step.numbers.keys).isSubset(of: TimelineVocabulary.numberKeys))
            #expect(Set(step.flags.keys).isSubset(of: TimelineVocabulary.flagKeys))
            // Each word is what the catalog lists for its field (a closed list falls back, never passes text on).
            for (key, word) in step.codes { #expect(TimelineVocabulary.word(key, word.value) == word.value || key == "path", "\(key)") }
        }
        let link = steps[0]
        #expect(link.codes["verdict"]?.value == "queue_limited")
        #expect(link.codes["waited"]?.value == "input")
        #expect(link.codes["behind"]?.value == "bulk")
        #expect(link.codes["network"]?.value == "cellular")
        #expect(link.codes["radio"]?.value == "5g")
        #expect(TimelineVocabulary.word("path", link.codes["path"]?.value ?? "") == "turn_tls")
        #expect(link.numbers["tx_kbps_p50"] == 430)
        #expect(link.numbers["tx_kbps"] == 410)
        // Every optional number is the value itself (`.map(Double.init)` on a UInt64 picks `init(bitPattern:)`).
        #expect(link.numbers["tx_kbps_peak"] == 520)
        #expect(link.numbers["rtt_ms"] == 140)
        #expect(link.numbers["rtt_var_ms"] == 30)
        #expect(link.numbers["rtt_min_ms"] == 120)
        #expect(link.numbers["rtt_max_ms"] == 180)
        #expect(link.numbers["rx_kbps_peak"] == 60)
        #expect(link.numbers["peer_wait_ms"] == nil)
        #expect(link.numbers["rx_kbps_p50"] == nil)
        #expect(link.numbers["gaps"] == nil)
        #expect(link.flags == ["vpn": true, "expensive": true, "constrained": false])
        #expect(steps[2].codes["lane"]?.value == "input")
        #expect(steps[2].numbers["queue_age_ms"] == 700)
        #expect(steps[1].flags == ["own_stream": true])
    }

    @Test func aWordTheLibraryNeverSendsFallsBackToAListedOne() {
        var odd = window()
        odd.verdict = "My Workspace"
        odd.waited = "/Users/me"
        let link = odd.steps(codes: [:], path: "direct", network: .init())[0]
        #expect(TimelineVocabulary.word("verdict", link.codes["verdict"]?.value ?? "") == "app_limited")
        #expect(TimelineVocabulary.word("waited", link.codes["waited"]?.value ?? "") == "unknown")
        #expect(link.codes["radio"] == nil)
    }

    @Test func oneLaneWithAnEmptyQueueGetsNoStepOfItsOwn() {
        var quiet = window()
        quiet.verdict = "app_limited"
        quiet.waited = nil
        quiet.behind = nil
        quiet.lanes = [.init(lane: "bulk", ownStream: true, bytesOut: 9_000, bytesIn: 0, queuedBytesMax: 0, queueAgeMaxMs: 0, blockedMs: 0)]
        let steps = quiet.steps(codes: [:], path: "direct", network: .init())
        #expect(steps.map(\.name.value) == ["link_window"])
        #expect(steps[0].volume == .high)
        #expect(window().steps(codes: [:], path: "direct", network: .init())[0].volume == .normal)
    }
}
