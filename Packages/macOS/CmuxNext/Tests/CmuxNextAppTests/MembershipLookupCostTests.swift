import AppKit
@testable import CmuxNextApp
import Foundation
import Testing

/// Field hang 8037fb8209 (hq#40897; again as 437426f459 and 406e88c3fc on NIGHTLY 6666eeb and 959c8aa, 2026-11-30):
/// the main thread spent up to 3 s in `MachineRegistry.workspace(id:)` under `WindowManager.reconcileMembership`,
/// which each store's workspace-list hook runs. The pass asked `workspace(id:)` for every live id of every Cloud
/// machine, again for each unowned id and each window member: each call walks the remote daemons and retains each one.
///
/// The test connects `machines` Cloud machines of `perMachine` workspaces each, one of them opened in a window, runs
/// ONE `reconcileMembership` and counts the reads of every daemon's workspace list (`DaemonStore.workspaceListReads`;
/// each `workspace(id:)` reads this Mac's list, then each remote's it walks). The pass resolves its ids from one
/// `workspaceIndex()`, so the reads per daemon have no session size in them.
@MainActor @Suite(.serialized, .closesItsWindows)
struct MembershipLookupCostTests {
    /// The most reads of one daemon's workspace list a membership pass may make, at any session size. A constant with
    /// headroom for the pass's other readers; per-id lookups read the first daemons once per id (480 at 12 x 40).
    static let readsPerDaemonBound = 20

    @Test(arguments: [(4, 10), (12, 40)])
    func oneMembershipPassResolvesNoIdPerMachine(machines: Int, perMachine: Int) {
        let services = UnopenedCloudMachinesTests.services()
        defer { UnopenedCloudMachinesTests.closeWindows(services) }
        for m in 0..<machines {
            UnopenedCloudMachinesTests.machine(services, id: "vm-\(m)", workspaces: (0..<perMachine).map { "ws-\(m)-\($0)" })
        }
        _ = services.windows.registry.apply { $0.openWindow(id: "w-person", workspaceIDs: ["ws-0-0"]) }
        services.windows.reconcileMembership() // settles the first placement
        // The path under test ran: the opened machine's other workspaces joined its window, the rest stay out.
        #expect(services.windows.registry.value.owner(of: "ws-0-\(perMachine - 1)") == "w-person")
        #expect(services.windows.registry.value.owner(of: "ws-1-0") == nil)

        let daemons = services.machines.daemons
        let before = daemons.map(\.store.workspaceListReads)
        services.windows.reconcileMembership()
        let reads = zip(daemons, before).map { $0.store.workspaceListReads - $1 }
        print("membership-lookups machines=\(machines) per_machine=\(perMachine) list_reads_local=\(reads[0]) list_reads_max=\(reads.max() ?? 0) list_reads_total=\(reads.reduce(0, +))")
        #expect(reads.allSatisfy { $0 <= Self.readsPerDaemonBound },
                "one membership pass read a daemon's workspace list up to \(reads.max() ?? 0) times for \(machines * perMachine) workspaces: \(reads)")
    }
}
