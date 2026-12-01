import CmuxNextActions
import CmuxNextDaemon
import Foundation
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextHomeEngine
import CmuxNextWakeups

/// #25262 (cmux NEXT nightly 4023940374302): a Chief subagent's chat tab said "This chat belongs
/// to another machine, so it does not run here", and Retry never helped. Its record names the
/// Chief home it was made under (`chief:01c91c5e`, NIGHTLY's per-build home
/// `~/.cmux/chief/com.cmuxterm.app.nightly.cmux-next` before NIGHTLY moved to the shared
/// `default` home), not the app's current one (`chief:b902d10e`), so the tab was taken for
/// another machine's. Every `chief:<home id>` a tab of this Mac's tree names is a Chief home of
/// this Mac: its chat opens from that home's acpmux, or from this Mac's when it runs there.
@MainActor struct ChiefSubagentTabsOfAnotherChiefHomeTests {
    private struct Reached: Error {
        let host: String
    }

    /// A pane host that only says it was reached.
    private struct NamedHost: AgentPaneHostProviding {
        let name: String
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw Reached(host: name) }
        func sessionFolder(sessionId: String) async throws -> AgentPaneSessionFolder? { nil }
        func putFile(sessionId: String, name: String, data: Data) async throws -> String { "" }
    }

    private func reached(_ host: (any AgentPaneHostProviding)?, session: String) async -> String? {
        guard let host else { return nil }
        do {
            _ = try await host.handshake(sessionId: session)
            return nil
        } catch let reached as Reached {
            return reached.host
        } catch {
            return nil
        }
    }

    private let local = "install:3f2a"
    private let kept = "01a1201b-d3c3-7be1-8c40-1f1cbc87b8dc"

    /// `<base>/default` (the app's Chief home) and `<base>/com.cmuxterm.app.nightly.cmux-next`
    /// (the old one), whose own acpmux keeps the subagent's chat on disk (its daemon has ended).
    private func homes() throws -> (base: URL, current: ChiefHome, old: URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("chief-other-home-\(UUID().uuidString)/chief", isDirectory: true)
        let current = ChiefHome(root: base.appendingPathComponent("default", isDirectory: true), isolated: false,
                                buildID: ChiefHome.nightlyBundleID)
        let old = base.appendingPathComponent("com.cmuxterm.app.nightly.cmux-next", isDirectory: true)
        try FileManager.default.createDirectory(at: current.root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: old.appendingPathComponent("acpmux/sessions/\(kept)", isDirectory: true),
                                                withIntermediateDirectories: true)
        return (base, current, old)
    }

    /// Another machine's tree is that machine's: a `chief:` host there is its Chief, so the tab
    /// still attaches through that machine's daemon.
    @Test func aChiefTabInAnotherMachinesTreeStaysThatMachines() {
        let record = AgentSessionRef(host: "chief:01c91c5e", session: kept, harness: "claude")
        #expect(AgentPaneHostKind(record, localHost: local, chiefHost: "chief:b902d10e", listedHere: false) == .remote)
        // The app's own Chief home is this Mac's wherever the tab is listed (as before).
        let own = AgentSessionRef(host: "chief:b902d10e", session: kept, harness: "claude")
        #expect(AgentPaneHostKind(own, localHost: local, chiefHost: "chief:b902d10e", listedHere: false) == .chief)
    }
}
