@testable import CmuxNextSidebar
import Testing

/// RFD 0226 migration row 5: a sections pass asked Rust for every machine's header, once per machine per pass. Leo,
/// 2026-11-30: "but the app's inrfa sshould be separatee out from its renderers". The header rules are pure, so a pass
/// over machines whose inputs were seen before asks Rust nothing, and a cached answer is the one Rust gives.
struct SidebarMachineHeaderCacheTests {
    @Test func aRepeatedPassOverTheSameMachinesAsksRustNoHeaders() {
        let headers = RustReplyCache<SidebarBridgeRules.HeaderRequest, SidebarBridgeRules.HeaderAnswer>()
        let rules = SidebarBridgeRules(headers: headers)
        let connections = ["connected", "connecting", "disconnected", "failed"]
        // One pass of 400 machines over every connection and compatibility a header can have.
        func pass() -> [SidebarMachine.Status?] {
            (0..<400).map { index in
                rules.machineStatus(kind: index.isMultiple(of: 3) ? .ssh : .cloud, connection: connections[index % 4], live: !index.isMultiple(of: 5),
                                    compatibility: ["current", "limited", "incompatible", nil][index % 4], startupUnavailable: index.isMultiple(of: 7))?.status
            }
        }
        let first = pass()
        let asked = headers.calls
        #expect(asked <= 2 * 4 * 2 * 4 * 2, "the first pass asked \(asked) headers for at most 128 distinct inputs")
        #expect(first.allSatisfy { $0 != nil }, "Rust refused a header")
        #expect(pass() == first)
        #expect(headers.calls == asked, "a repeated pass asked Rust \(headers.calls - asked) headers")
    }

    @Test func aCachedHeaderIsRustsAnswer() {
        let rules = SidebarBridgeRules(headers: RustReplyCache())
        // A live connected remote machine on a limited build says Update Available and names its compatibility.
        let limited = rules.machineStatus(kind: .cloud, connection: "connected", live: true, compatibility: "limited", startupUnavailable: false)
        #expect(limited?.status == .updateAvailable && limited?.compatibilityDetail == true)
        let again = rules.machineStatus(kind: .cloud, connection: "connected", live: true, compatibility: "limited", startupUnavailable: false)
        #expect(again?.status == limited?.status && again?.compatibilityDetail == limited?.compatibilityDetail)
        // This Mac's daemon has no compatibility level, and an offered SSH update reads Update Available.
        #expect(rules.machineStatus(kind: .local, connection: "connected", live: true, compatibility: "limited", startupUnavailable: false)?.status == .connected)
        #expect(rules.sshStatus(link: .connected, updateOffered: true, compatibilityKnown: false)?.status == .updateAvailable)
    }
}
