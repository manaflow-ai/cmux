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
        #expect(lan.transportTitle == "WireGuard")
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
        while reads < 3 { try await Task.sleep(for: .milliseconds(5)) } // test: waits for the reads
        follow.cancel()
        await follow.value
        let after = reads
        try await Task.sleep(for: .milliseconds(30)) // test: no read after the follower ended
        #expect(reads == after)
    }
}
