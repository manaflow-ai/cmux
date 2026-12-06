import CmuxNextCompat
import Foundation
@testable import CmuxNextSidebar
import Testing

/// Leo, ask-c57a1d836e (paraphrased): the app is clearly not following the Chrome rendering-model RFDs (RFD 0226: the main
/// thread draws cached state). His NIGHTLY 1e406d1 was busy in 293 of 303 main-thread samples; the sidebar rows pass took
/// 150, 14 of them one synchronous `sidebar_bridge` call per machine header per pass. A header is a pure function of its
/// fields, so an unchanged machine asks Rust nothing after its first pass. Prints `SIDEBAR-HEADER-DURESS` lines.
@Suite(.serialized) struct SidebarMachineHeaderCacheTests {
    private static let connections = ["connected", "connecting", "disconnected", "failed"]

    /// One pass's header asks for `count` machines, as `SidebarBridge.machine(for:)` makes them.
    private static func pass(_ count: Int, _ headers: SidebarMachineHeaders) -> [SidebarMachine.Status?] {
        (0..<count).map { index in
            SidebarBridgeRules().machineStatus(kind: index.isMultiple(of: 3) ? .ssh : .cloud, connection: connections[index % 4],
                                               live: index % 5 != 0, compatibility: index.isMultiple(of: 7) ? "limited" : "current",
                                               startupUnavailable: false, headers: headers)?.status
        }
    }

    private static func calls(_ body: () -> Void) -> Int {
        let meter = BridgeByteMeter()
        BridgeByteMeter.$current.withValue(meter) { body() }
        return meter.reading.ops["sidebar.sidebar_bridge"]?.calls ?? 0
    }

    @Test func anUnchangedMachineAsksRustNothingAfterItsFirstPass() {
        let headers = SidebarMachineHeaders()
        var first: [SidebarMachine.Status?] = []
        let firstAsked = Self.calls { first = Self.pass(50, headers) }
        #expect(first.allSatisfy { $0 != nil }, "the library did not answer a header")
        #expect(firstAsked > 0 && firstAsked < 50, "the first pass asks once per distinct header (\(firstAsked))")
        var again: [SidebarMachine.Status?] = []
        let asked = Self.calls { again = Self.pass(50, headers) }
        #expect(asked == 0, "a pass over 50 unchanged machines made \(asked) sidebar_bridge calls")
        #expect(again == first)
        // A cached answer is the one Rust gives: the uncached call agrees for every header.
        #expect(first == (0..<50).map { Self.uncached($0) })
    }

    /// SSH headers share the cache: a repeated pass over unchanged SSH links asks Rust nothing.
    @Test func anUnchangedSSHHeaderAsksRustNothingAfterItsFirstPass() {
        let headers = SidebarMachineHeaders(), links: [SidebarMachine.Status] = [.connected, .connecting, .offline]
        func pass(_ cache: SidebarMachineHeaders?) -> [SidebarMachine.Status?] {
            (0..<30).map { SidebarBridgeRules().sshStatus(link: links[$0 % 3], updateOffered: $0.isMultiple(of: 4), compatibilityKnown: true, headers: cache)?.status }
        }
        var first: [SidebarMachine.Status?] = []
        _ = Self.calls { first = pass(headers) }
        var again: [SidebarMachine.Status?] = []
        let asked = Self.calls { again = pass(headers) }
        #expect(first.allSatisfy { $0 != nil }, "the library did not answer an SSH header")
        #expect(asked == 0, "a pass over 30 unchanged SSH links made \(asked) sidebar_bridge calls")
        #expect(again == first)
        #expect(first == pass(nil), "a cached SSH header is Rust's answer")
    }

    private static func uncached(_ index: Int) -> SidebarMachine.Status? {
        let request: [String: RuleJSON] = ["rule": "machine_status", "kind": .string((index.isMultiple(of: 3) ? SidebarMachine.Kind.ssh : .cloud).rawValue),
                                           "connection": .string(connections[index % 4]), "live": .bool(index % 5 != 0),
                                           "compatibility": .string(index.isMultiple(of: 7) ? "limited" : "current"),
                                           "startup_unavailable": .bool(false)]
        return RustSidebarClient.call("sidebar_bridge", RuleJSON.object(request), as: HeaderReply.self).flatMap { SidebarMachine.Status(rawValue: $0.status) }
    }

    /// The duress number: one pass's headers at 1, 10 and 50 machines, the old path (a Rust call each) against the cache.
    @Test func aPassAtFiftyMachinesCostsLookupsNotCalls() {
        let headers = SidebarMachineHeaders()
        _ = Self.pass(50, headers)
        for count in [1, 10, 50] {
            let rounds = 200
            let before = Self.nanoseconds(rounds) { for index in 0..<count { _ = Self.uncached(index) } }
            let after = Self.nanoseconds(rounds) { _ = Self.pass(count, headers) }
            print("SIDEBAR-HEADER-DURESS machines=\(count) before_us_per_pass=\(before / 1_000) after_us_per_pass=\(after / 1_000)")
            if count == 50 { #expect(after < before, "the cached pass (\(after) ns) is no cheaper than \(count) Rust calls (\(before) ns)") }
        }
    }

    private static func nanoseconds(_ rounds: Int, _ body: () -> Void) -> UInt64 {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<rounds { body() }
        return (DispatchTime.now().uptimeNanoseconds - start) / UInt64(rounds)
    }
}
