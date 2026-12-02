import AppKit
import CmuxNextAgentLanes
@testable import CmuxNextApp
@testable import CmuxNextControl
import CmuxNextDaemon
import CmuxNextRemote
import Foundation
import Testing

/// The control snapshot's Search Tabs facts are kept between publishes: a publish with nothing
/// changed builds no closed-tab list (cmux8s sidebar-churn bench, 150 workspaces: rebuilding it on
/// every publish was about 10% of main while idle), and the kept facts equal a fresh build.
@MainActor @Suite(.serialized)
struct TabSearchFactsIncrementalTests {
    /// One publish's reads, in `ControlSnapshotPublisher.publishNow`'s order.
    private static func publish(_ services: AppServices, _ cache: ControlWorkspaceInfoCache) -> ControlTabSearchFacts {
        _ = ControlSnapshotPublisher.topology(services, cache: cache)
        return TabSearchFactsBuilder.facts(services, cache: cache)
    }

    @Test func anUnchangedPublishBuildsNoClosedTabList() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let cache = ControlWorkspaceInfoCache()
        let start = cache.memoBuilds
        let first = Self.publish(services, cache)
        let afterFirst = cache.memoBuilds
        #expect(afterFirst > start, "the first publish kept no tab search facts")
        let second = Self.publish(services, cache)
        #expect(cache.memoBuilds == afterFirst, "an unchanged publish built the tab search facts again")
        #expect(second == first)
        #expect(second.closed == TabSearchFactsBuilder.facts(services).closed)
    }

    @Test func searchTitlesIncludeLocalAndRemoteWorkspacesInRegistryOrder() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let host = try SSHHost(destination: SSHDestination(parsing: "test@tab-search.invalid"))
        let remote = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                       paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                                       environment: { [:] }, mainWork: services.mainWork)
        services.machines.add(remote)

        func workspace(_ id: UInt64, hasChat: Bool = false) -> WorkspaceSnapshot {
            let pane = PaneID(rawValue: id)
            var tab = TabSnapshot(surface: SurfaceID(rawValue: id), kind: .conversation, title: "Chat \(id)")
            tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:this-mac", session: "s-\(id)", harness: "claude"))
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(pane), panes: [PaneSnapshot(id: pane, tabs: [tab])])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "Workspace \(id)", screens: hasChat ? [screen] : [])
        }
        let localStore = services.daemon.store
        let remoteStore = remote.daemon.store
        localStore.apply(snapshot: DaemonTree(workspaces: [workspace(2, hasChat: true), workspace(1)]))
        remoteStore.apply(snapshot: DaemonTree(workspaces: (UInt64(3)...1_002).reversed().map { workspace($0, hasChat: $0 == 3) }))

        let withOwners = services.machines.allWorkspaces
        let modelOrder = services.machines.workspaceModels.map(ObjectIdentifier.init)
        #expect(modelOrder == withOwners.map { ObjectIdentifier($0.0) })
        #expect(withOwners.count == 1_002)
        let expected = TabSearchFactsBuilder.titles(withOwners.map(\.0), TabTitleResolver(services: services))
        let localTab = try #require(localStore.tab(surface: 2))
        let remoteTab = try #require(remoteStore.tab(surface: 3))
        #expect(Set(expected.keys) == Set([localTab.id, remoteTab.id]))
        let cache = ControlWorkspaceInfoCache()
        #expect(TabSearchFactsBuilder.facts(services, cache: cache).titles == expected)
        #expect(TabSearchFactsBuilder.facts(services, cache: cache).titles == expected)

        // Compare the old and new list construction against the same stores.
        func measure(_ models: () -> [WorkspaceModel]) -> Duration {
            var count = 0
            let elapsed = ContinuousClock().measure {
                for _ in 0..<100 { count += models().count }
            }
            #expect(count == 100 * modelOrder.count)
            return elapsed
        }
        let before = measure { services.machines.allWorkspaces.map(\.0) }
        let after = measure { services.machines.workspaceModels }
        print("SEARCH-TABS-WORKSPACES workspaces=\(modelOrder.count) rounds=100 before=\(before) after=\(after)")
    }
}
