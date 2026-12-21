import Foundation
import Testing
@testable import CmuxMobileModel

/// The link report Settings → Transport → Connection and the DEV link overlay show: path names match
/// the Rust link's `PathLabel`, the demo reports are what captures expect, and the overlay switch is
/// in the catalog, off by default.
@MainActor
@Suite struct MacLinkReportTests {
    /// The raw values are the Rust link's `PathLabel` names (`cmux_mobile_link::link_report`):
    /// `FFIMacLink` maps the FFI enum to these, and an unknown one reads as no path.
    @Test func pathNamesMatchTheRustLabels() {
        #expect(MacLinkReport.Path.allCases.map(\.rawValue) == [
            "direct-lan", "direct-internet", "direct-tailnet", "turn", "turn-tls", "https-relay", "none",
        ])
        #expect(MacLinkReport.Path.allCases.filter(\.isDirect) == [.directLAN, .directInternet, .directTailnet])
        #expect(MacLinkReport.Path(rawValue: "quic") == nil)
    }

    @Test func everyPathHasATitle() {
        let titles = MacLinkReport.Path.allCases.map(\.title)
        #expect(titles.allSatisfy { !$0.isEmpty && !$0.hasPrefix("mobile.") })
        #expect(Set(titles).count == titles.count)
        #expect(MacLinkReport.Path.directLAN.title == "Direct LAN")
        #expect(MacLinkReport.Path.turn.title == "TURN relay")
    }

    /// A relay is slower than the LAN in every demo, and a demo says what path it is.
    @Test func demoReportsOrderByPath() throws {
        for path in MacLinkReport.Path.allCases {
            #expect(MacLinkReport.demo(path).path == path)
        }
        let lan = try #require(MacLinkReport.demo(.directLAN).echoMillis)
        let turn = try #require(MacLinkReport.demo(.turn).echoMillis)
        let https = try #require(MacLinkReport.demo(.httpsRelay).echoMillis)
        #expect(lan < turn && turn < https)
        #expect(MacLinkReport.demo(.none).rttMillis == nil)
    }

    @Test func candidatesAndOverlayLine() {
        let lan = MacLinkReport.demo(.directLAN)
        #expect(lan.candidates == "host → host")
        #expect(lan.transportTitle == "Built-in")
        #expect(lan.overlayLine.contains("RTT") && lan.overlayLine.contains("Echo"))
        // Nothing measured yet: dashes, never a zero.
        let fresh = MacLinkReport(transport: "webrtc", path: .directLAN)
        #expect(fresh.candidates == nil)
        #expect(fresh.transportTitle == "WebRTC")
        #expect(fresh.overlayLine == "RTT – · Echo –")
        // An echo is shown only once a keystroke was echoed.
        let unechoed = MacLinkReport(transport: "wireguard", path: .turn, rttMillis: 60, echoMillis: 70, echoSamples: 0)
        #expect(unechoed.overlayLine.hasSuffix("Echo –"))
    }

    /// What a transport change should move shows only once the link measured it: a fresh link, and a
    /// link that never moved, uploaded or needed repair, say nothing rather than a row of zeros.
    @Test func proofLinesAppearOnlyWithSomethingToSay() {
        let fresh = MacLinkReport(transport: "wireguard", path: .directLAN).proof
        #expect(fresh == MacLinkReport.Proof())
        #expect(fresh.checksLine == nil && fresh.heldUploadLine == nil && fresh.peakLine == nil && fresh.repairLine == nil)
        #expect(fresh.inputRoundTrip.samples == 0 && fresh.busyRoundTrip.samples == 0 && fresh.afterPathChange.samples == 0)

        // A quiet LAN link: keys and checks, no path change, no held-back upload, repair never on.
        let lan = MacLinkReport.demo(.directLAN).proof
        #expect(lan.inputRoundTrip.samples > 0 && lan.busyRoundTrip.samples == 0 && lan.afterPathChange.samples == 0)
        #expect(lan.checksLine != nil && lan.peakLine != nil)
        #expect(lan.heldUploadLine == nil && lan.repairLine == nil)

        // A relayed link that moved, uploaded and repaired: every line, with its numbers.
        let turn = MacLinkReport.demo(.turn).proof
        let checks = turn.checksLine ?? ""
        #expect(["24", "3", "2", "1"].allSatisfy { checks.contains($0) })
        #expect(checks.contains("slow") && checks.contains("on input") && checks.contains("failed"))
        #expect(turn.heldUploadLine == MacLinkReport.Proof.rate(2_267_000))
        let peak = turn.peakLine ?? ""
        #expect(peak.contains(MacLinkReport.Proof.rate(2_300_000)) && peak.contains(MacLinkReport.Proof.rate(9_318_000)))
        #expect(peak.contains("up") && peak.contains("down"))
        let repair = turn.repairLine ?? ""
        #expect(repair.contains("2") && repair.contains("40"))
        #expect(turn.afterPathChange.millis == 81 && turn.busyRoundTrip.p50Millis == 110)
        // A rate reads in bytes per second, never a bare number.
        #expect(MacLinkReport.Proof.rate(2_267_000).hasSuffix("/s"))
        #expect(MacLinkReport.Proof.rate(0).hasSuffix("/s"))
        // Traffic one way only still has a peak; repair that turned on with nothing rebuilt still shows.
        #expect(MacLinkReport.Proof(peakReceiveBytesPerSecond: 9).peakLine != nil)
        #expect(MacLinkReport.Proof(repairTurnOns: 1, repairRebuilt: 0).repairLine != nil)
        #expect(MacLinkReport.Proof(repairTurnOns: nil, repairRebuilt: 4).repairLine == nil)
    }

    @Test func overlaySwitchIsInTheCatalogOffByDefault() throws {
        let entry = try #require(DevSwitches.named(MacLinkReport.overlaySwitchName))
        #expect(entry.key == "devswitch.debug.linkOverlay")
        #expect(entry.defaultValue == "off")
        #expect(entry.allows("on") && entry.allows("off"))
    }

    /// The store reads reports only while a view follows them, and stops when that view's task ends.
    @Test func followingReadsUntilCancelled() async throws {
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        var reads = 0
        store.readLinkReports = { reads += 1 }
        let follow = Task { await store.followLinkReports(every: .milliseconds(5)) }
        let waitDeadline103 = ContinuousClock.now + .seconds(60)
        while reads < 3, ContinuousClock.now < waitDeadline103 { try await Task.sleep(for: .milliseconds(5)) } // test: waits for the reads
        if reads < 3 { Issue.record("timed out after 60 s waiting for: reads < 3") }
        follow.cancel()
        await follow.value
        let after = reads
        try await Task.sleep(for: .milliseconds(30)) // test: no read after the follower ended
        #expect(reads == after)
    }
}
