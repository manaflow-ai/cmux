import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextSettings
import Testing

/// Every store a sidebar row reads reports its writes to ONE `WorkspaceRowChanges`: the composition root's
/// (`AppServices.rowChanges`), which each window's row feed hears. A store left on another instance writes what no
/// feed hears, so its rows go stale with no error; a Release build has no init that makes one, and these tests pin
/// that the root handed its instance to each, by name.
///
/// Each test builds the app's real services and checks at once, with no suspension between: the app-wide stores
/// (`AgentTurnStateStore.shared` and the others) take the sink of the last `AppServices` made, and another suite
/// makes its own.
@MainActor @Suite(.serialized) struct SidebarRowSinkWiringTests {
    @Test func theRootsInstanceIsTheRoot() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        #expect(services.rowChanges.isRoot, "AppServices.rowChanges is not the root instance")
        #expect(!WorkspaceRowChanges().isRoot, "an instance a test makes reads as the root's")
    }

    /// Each store by its own name, so a failure says which one the root missed.
    @Test func everyStoreARowReadsReportsToTheRootsInstance() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let window = services.windows.state(for: "sink-wiring")
        let tabs = services.agentTabs
        let sinks: [(store: String, sink: WorkspaceRowChanges)] = [
            ("the local daemon's DaemonStore", services.machines.local.store.rows),
            ("a window's TabSelectionMemory (state.selection)", window.selection.rows),
            ("WindowRegistryStore (windows.registry)", services.windows.registry.rows),
            ("AgentCloudStartTitles (cloudStartTitles)", services.cloudStartTitles.rows),
            ("NewTabPageIDs (agentTabs.pageTabs)", tabs.pageTabs.rows),
            ("AgentTurnStateStore.shared", AgentTurnStateStore.shared.rows),
            ("ProgramStatusSeenStore.shared", ProgramStatusSeenStore.shared.rows),
            ("StatusMapping.shared (its SidebarStatusSeenStore)", StatusMapping.shared.rows),
        ]
        for (store, sink) in sinks {
            #expect(sink === services.rowChanges, "\(store) does not report to AppServices.rowChanges: its rows would go stale")
        }
        // The app's own list (the launch precondition's) names the same stores once they exist, and finds none detached.
        let listed = services.rowSinks.map(\.store)
        for store in ["AgentTurnStateStore.shared", "ProgramStatusSeenStore.shared", "StatusMapping.shared (SidebarStatusSeenStore)",
                      "AgentCloudStartTitles", "WindowRegistryStore", "DaemonStore(local)", "TabSelectionMemory(window sink-wiring)", "NewTabPageIDs"] {
            #expect(listed.contains(store), "AppServices.rowSinks does not list \(store): the launch check would not see it")
        }
        #expect(services.detachedRowSinks.isEmpty, "not reporting to AppServices.rowChanges: \(services.detachedRowSinks)")
    }

    /// A machine the app adds: its session hands the root's instance to its daemon service's store.
    @Test func aMachinesStoreReportsToTheRootsInstance() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        // `debug.cloud_machine_fixture {churn}` adds SSH machines with no link, through the session's own init.
        _ = DebugCloudMachineFixture.churn(["machines": 2], services: services)
        let remote = services.machines.ssh
        try #require(remote.count == 2, "fixture: \(remote.count) machines, not two")
        for session in remote {
            #expect(session.daemon.store.rows === services.rowChanges, "machine \(session.machineID)'s DaemonStore does not report to AppServices.rowChanges")
        }
        #expect(services.rowSinks.count { $0.store.hasPrefix("DaemonStore(") } == 3, "AppServices.rowSinks lists \(services.rowSinks.map(\.store))")
        #expect(services.detachedRowSinks.isEmpty, "not reporting to AppServices.rowChanges: \(services.detachedRowSinks)")
    }

    /// The check itself: a store on an instance of its own is named, and so is a root that is not one.
    @Test func aStoreOnAnotherInstanceIsNamed() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        #expect(services.detachedRowSinks.isEmpty)
        StatusMapping.shared.rows = WorkspaceRowChanges()
        defer { StatusMapping.shared.rows = services.rowChanges }
        #expect(services.detachedRowSinks == ["StatusMapping.shared (SidebarStatusSeenStore)"])
    }

    /// `debug.sidebar_perf` counts them at each call (`row_keys_detached`), so a bench build asserts zero through
    /// the verb: none in a wired app, with the tab store and a window made after launch, and one once a store is
    /// on another instance.
    @Test func thePerfReportCountsTheStoresOnAnotherInstance() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        #expect(services.sidebarPerf(reset: false, audit: nil)["row_keys_detached"] == 0)
        _ = (services.agentTabs, services.windows.state(for: "sink-wiring-perf"))
        #expect(services.sidebarPerf(reset: false, audit: nil)["row_keys_detached"] == 0, "made after launch: \(services.detachedRowSinks)")
        StatusMapping.shared.rows = WorkspaceRowChanges()
        defer { StatusMapping.shared.rows = services.rowChanges }
        #expect(services.sidebarPerf(reset: false, audit: nil)["row_keys_detached"] == 1)
    }
}
