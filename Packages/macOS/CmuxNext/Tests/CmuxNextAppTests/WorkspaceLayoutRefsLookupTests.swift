import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDaemonService
@testable import CmuxNextSidebar
import Foundation
import Testing

/// `WorkspaceLayoutRefs.workspace(for:)` resolves a layout ref from the store's resource index and a per-value session
/// map, not a fresh `machines.daemons` array and a workspace scan per ref (field hangs: a sidebar pass at 88 machines
/// spent ~1.8 s over 25 stalls there). The answers are the old scan's.
@MainActor @Suite(.serialized)
struct WorkspaceLayoutRefsLookupTests {
    static func workspace(_ handle: UInt64, _ resource: String) -> WorkspaceSnapshot {
        WorkspaceSnapshot(id: WorkspaceHandle(rawValue: handle), key: nil, resourceID: ResourceID(rawValue: resource), name: resource, screens: [])
    }

    static func machines(_ workspaces: [WorkspaceSnapshot]) -> MachineRegistry {
        _ = NSApplication.shared
        let machines = MachineRegistry(local: DaemonService())
        machines.local.store.apply(snapshot: DaemonTree(registryID: "s-local", workspaces: workspaces))
        return machines
    }

    @Test func resolvesAnOpenWorkspaceAndNothingElse() throws {
        let machines = Self.machines([Self.workspace(1, "ws_a"), Self.workspace(2, "ws_b")])
        let refs = WorkspaceLayoutRefs(machines: machines)
        let (found, daemon) = try #require(refs.workspace(for: .workspace("s-local:ws_b")))
        #expect(found.resourceID?.rawValue == "ws_b")
        #expect(daemon === machines.local)
        #expect(refs.workspace(for: .workspace("s-local:ws_closed")) == nil) // closed
        #expect(refs.workspace(for: .workspace("s-other:ws_a")) == nil) // another device's session
        #expect(refs.workspace(for: .workspace("ws_a")) == nil) // unqualified
        #expect(refs.activationID(for: .workspace("ws_a")) == "ws_a") // an older prototype's bare id still activates
    }

    /// The session map is kept for the value's life; the workspaces are not: a workspace that opens on a known
    /// session after the first lookup resolves through the same value.
    @Test func aWorkspaceOpenedAfterTheFirstLookupResolves() throws {
        let machines = Self.machines([Self.workspace(1, "ws_a")])
        let refs = WorkspaceLayoutRefs(machines: machines)
        #expect(refs.workspace(for: .workspace("s-local:ws_new")) == nil)
        machines.local.store.apply(snapshot: DaemonTree(registryID: "s-local", workspaces: [Self.workspace(1, "ws_a"), Self.workspace(2, "ws_new")]))
        #expect(refs.workspace(for: .workspace("s-local:ws_new"))?.0.resourceID?.rawValue == "ws_new")
    }

    /// Copies of one value (a pass's closures capture it) share the session map; a new value reads the machines again.
    @Test func aNewValueSeesASessionThatConnectedLater() throws {
        let machines = MachineRegistry(local: DaemonService())
        let before = WorkspaceLayoutRefs(machines: machines)
        #expect(before.workspace(for: .workspace("s-late:ws_a")) == nil)
        machines.local.store.apply(snapshot: DaemonTree(registryID: "s-late", workspaces: [Self.workspace(1, "ws_a")]))
        #expect(WorkspaceLayoutRefs(machines: machines).workspace(for: .workspace("s-late:ws_a")) != nil)
    }
}
