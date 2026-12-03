import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Testing
@testable import CmuxNextApp

/// A Cloud chat started from this Mac's tab shows in that tab, in place (cmux#47677): its Cloud workspace is
/// held out of every window from before it is made, the Mac tab draws its page, and each side's close ends the pairing.
@MainActor
struct CloudFrontedChatsTests {
    private let mac = AgentTabKey(machine: "local", key: "mac-tab")
    private let front = CloudFrontedChats.Front(machine: "vm-1", key: "cloud-tab", workspace: "cloud-ws")

    @Test func aStartHoldsItsWorkspaceBeforeItListsAndTheMacTabShowsTheChat() {
        let fronts = CloudFrontedChats()
        #expect(fronts.isEmpty)
        fronts.hold("cloud-ws")
        #expect(fronts.workspaceIDs == ["cloud-ws"])
        #expect(fronts.front(of: mac) == nil)
        fronts.front(mac, with: front)
        #expect(fronts.front(of: mac) == front)
        #expect(fronts.workspaceIDs == ["cloud-ws"])
        #expect(fronts.mac(showing: front.tab) == mac)
        #expect(fronts.mac(showingWorkspace: "cloud-ws") == mac)
        #expect(fronts.front(of: AgentTabKey(machine: "vm-1", key: "mac-tab")) == nil)
    }

    @Test func closingTheMacTabEndsTheCloudChat() {
        let fronts = CloudFrontedChats()
        var closed: [CloudFrontedChats.Front] = [], reshown: [AgentTabKey] = []
        fronts.closeCloud = { closed.append($0) }
        fronts.reshow = { mac, _ in reshown.append(mac) }
        fronts.front(mac, with: front)
        fronts.gone(mac)
        #expect(closed == [front])
        #expect(reshown.isEmpty)
        #expect(fronts.isEmpty)
        #expect(fronts.workspaceIDs.isEmpty)
    }

    @Test func theCloudTabGoingGivesTheMacTabItsOwnPageBack() {
        let fronts = CloudFrontedChats()
        var closed: [CloudFrontedChats.Front] = [], reshown: [AgentTabKey] = []
        fronts.closeCloud = { closed.append($0) }
        fronts.reshow = { mac, _ in reshown.append(mac) }
        fronts.front(mac, with: front)
        fronts.gone(AgentTabKey(machine: "vm-1", key: "other"))
        #expect(fronts.front(of: mac) == front)
        fronts.gone(front.tab)
        #expect(reshown == [mac])
        #expect(closed.isEmpty)
        #expect(fronts.front(of: mac) == nil)
    }

    /// cmux#55066: the Cloud tab going (its first turn failed on a used-up limit, its machine stopped) tells the app
    /// which Mac tab and which Cloud chat ended, so the Mac tab's page says so and gets the start's prompt back,
    /// never a blank chat.
    @Test func theCloudTabGoingSaysWhichChatEndedWhenTheMacTabDrawsAgain() {
        let fronts = CloudFrontedChats()
        var events: [String] = []
        fronts.reshow = { mac, cloud in events.append("reshow \(mac.key) after \(cloud.key)") }
        fronts.front(mac, with: front)
        fronts.gone(mac)
        #expect(events.isEmpty, "closing the Mac tab ends the chat on purpose: no notice")
        fronts.front(mac, with: front)
        fronts.gone(front.tab)
        #expect(events == ["reshow mac-tab after cloud-tab"])
    }

    @Test func frontsLastAcrossARelaunch() throws {
        let suite = "CloudFrontedChatsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fronts = CloudFrontedChats()
        fronts.defaults = { defaults }
        fronts.front(mac, with: front)
        let relaunched = CloudFrontedChats()
        relaunched.defaults = { defaults }
        relaunched.restore()
        #expect(relaunched.front(of: mac) == front)
        #expect(relaunched.workspaceIDs == ["cloud-ws"])
        relaunched.gone(mac)
        #expect(defaults.data(forKey: CloudFrontedChats.defaultsKey) == nil)
    }

    @Test func theMacTabReadsAsTheChatItShowsNeverNewTab() throws {
        let daemon = DaemonService()
        let ref = AgentSessionRef(host: "install:this-mac", session: nil, harness: "claude")
        var page = TabSnapshot(surface: 1, kind: .conversation, title: "about:blank", url: "about:blank")
        page.conversation = ConversationTabRef(agentSession: ref)
        var chat = TabSnapshot(surface: 2, kind: .conversation, title: "Fix the login flow", url: "about:blank")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:vm-1", session: "s-1", harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page, chat])])
        daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let macTab = try #require(daemon.store.tab(surface: 1)), cloudTab = try #require(daemon.store.tab(surface: 2))
        var titles = TabTitleResolver(newTabPages: [macTab.id])
        titles.chatTitle = { _ in "Fix the login flow" }
        #expect(titles.isNewTabPage(macTab), "fixture: before, the Mac tab is its New Tab page")
        titles.fronted = { $0.id == macTab.id ? cloudTab : nil }
        #expect(!titles.isNewTabPage(macTab))
        #expect(titles.title(macTab) == titles.title(cloudTab))
        #expect(titles.title(macTab) != Strings.untitledBrowser)
    }

    @Test func aDisconnectedFrontedTabReadsAsItsFallbackTitleNeverNewTab() throws {
        let daemon = DaemonService()
        let ref = AgentSessionRef(host: "install:this-mac", session: nil, harness: "claude")
        var page = TabSnapshot(surface: 1, kind: .conversation, title: "about:blank", url: "about:blank")
        page.conversation = ConversationTabRef(agentSession: ref)
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page])])
        daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let macTab = try #require(daemon.store.tab(surface: 1))
        var titles = TabTitleResolver(newTabPages: [macTab.id])
        titles.fronted = { _ in nil }
        titles.frontedFallbackTitle = { $0.id == macTab.id ? "cloud-chats-7" : nil }
        #expect(!titles.isNewTabPage(macTab))
        #expect(titles.title(macTab) == "cloud-chats-7")
        #expect(titles.title(macTab) != Strings.untitledBrowser)
    }

    @Test func pruneMissingMacTabsRemovesStalePersistedFronts() throws {
        let suite = "CloudFrontedChatsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fronts = CloudFrontedChats()
        fronts.defaults = { defaults }
        let liveMac = AgentTabKey(machine: "local", key: "live-tab")
        let staleMac = AgentTabKey(machine: "local", key: "stale-tab")
        fronts.front(liveMac, with: front)
        fronts.front(staleMac, with: CloudFrontedChats.Front(machine: "vm-2", key: "cloud-2", workspace: "ws-2"))
        let pruned = fronts.pruneMissingMacTabs(machine: "local") { $0 == "live-tab" }
        #expect(pruned == 1)
        #expect(fronts.front(of: liveMac) == front)
        #expect(fronts.front(of: staleMac) == nil)
        let relaunched = CloudFrontedChats()
        relaunched.defaults = { defaults }
        relaunched.restore()
        #expect(relaunched.front(of: liveMac) == front)
        #expect(relaunched.front(of: staleMac) == nil)
    }

    @Test func machineGoneUnfrontsEveryTabOnThatMachineAndReshows() {
        let fronts = CloudFrontedChats()
        var reshown: [String] = []
        fronts.reshow = { mac, cloud in reshown.append("\(mac.key)->\(cloud.key)") }
        let mac1 = AgentTabKey(machine: "local", key: "mac-1")
        let mac2 = AgentTabKey(machine: "local", key: "mac-2")
        let macOther = AgentTabKey(machine: "local", key: "mac-other")
        fronts.front(mac1, with: CloudFrontedChats.Front(machine: "vm-1", key: "cloud-1", workspace: "ws-1"))
        fronts.front(mac2, with: CloudFrontedChats.Front(machine: "vm-1", key: "cloud-2", workspace: "ws-2"))
        fronts.front(macOther, with: CloudFrontedChats.Front(machine: "vm-2", key: "cloud-3", workspace: "ws-3"))
        fronts.machineGone("vm-1")
        #expect(reshown == ["mac-1->cloud-1", "mac-2->cloud-2"])
        #expect(fronts.front(of: mac1) == nil)
        #expect(fronts.front(of: mac2) == nil)
        #expect(fronts.front(of: macOther)?.machine == "vm-2")
    }

    /// Two Mac tabs fronting the same Cloud tab list its key once, so the machine snapshot's live-tab map never
    /// traps on a duplicate key (Nightly crash: "Duplicate values for key" in the fronted-machine observer).
    @Test func twoMacTabsFrontingOneCloudTabListItsKeyOnce() {
        let fronts = CloudFrontedChats()
        fronts.front(mac, with: front)
        fronts.front(AgentTabKey(machine: "local", key: "mac-tab-2"), with: front)
        fronts.front(AgentTabKey(machine: "local", key: "mac-tab-3"), with: .init(machine: "vm-2", key: "cloud-tab", workspace: "ws-2"))
        #expect(fronts.fronts(onMachine: "vm-1").count == 2)
        #expect(fronts.cloudTabKeys(onMachine: "vm-1") == ["cloud-tab"])
        #expect(fronts.cloudTabKeys(onMachine: "vm-2") == ["cloud-tab"])
        #expect(fronts.cloudTabKeys(onMachine: "vm-3").isEmpty)
    }

    @Test func autoRetryClaimsOnceUntilCleared() {
        let fronts = CloudFrontedChats()
        #expect(fronts.claimAutoRetry(machine: "vm-1"))
        #expect(!fronts.claimAutoRetry(machine: "vm-1"))
        fronts.clearAutoRetry(machine: "vm-1")
        #expect(fronts.claimAutoRetry(machine: "vm-1"))
    }

    @Test func unavailableStateCoversEveryMachineCondition() {
        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .paused, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .paused(machine: "cloud-chats-7"))

        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .paused, resuming: true,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .resuming(machine: "cloud-chats-7"))

        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .running, resuming: false,
            connected: false, linkEnded: true, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .disconnected(machine: "cloud-chats-7"))

        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .running, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .connecting(machine: "cloud-chats-7"))

        #expect(CloudFrontedChatAvailability.state(
            machineName: "cloud-chats-7", hasSession: true, status: .running, resuming: false,
            connected: true, linkEnded: false, liveTabMissing: true,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .chatEnded)

        #expect(CloudFrontedChatAvailability.state(
            machineName: nil, hasSession: false, status: nil, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: false
        ) == .machineDeleted)

        #expect(CloudFrontedChatAvailability.state(
            machineName: nil, hasSession: false, status: nil, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: false, listed: false
        ) == .connecting(machine: nil))

        #expect(CloudFrontedChatAvailability.state(
            machineName: nil, hasSession: false, status: nil, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: false, restoring: false, listLoaded: false, listed: false
        ) == .signedOut)
    }

    @Test func noticeViewShowsMessageAndTriggersAction() {
        var clicked = 0
        let notice = CloudFrontedChatNoticeView(message: "cloud-chats-7 is paused", actionTitle: "Resume") {
            clicked += 1
        }
        #expect(notice.message == "cloud-chats-7 is paused")
        #expect(notice.actionTitle == "Resume")
        #expect(notice.glyph != nil)
        notice.triggerAction()
        #expect(clicked == 1)

        let connecting = CloudFrontedChatNoticeView(message: "Connecting to cloud-chats-7…")
        #expect(connecting.message == "Connecting to cloud-chats-7…")
        #expect(connecting.actionTitle == nil)
    }

    @Test func persistedMetadataSurvivesRelaunchAndDecodesLegacyEntries() throws {
        let suite = "CloudFrontedChatsTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Legacy JSON without session/host/surface/title still restores cleanly.
        let legacyJSON = Data(#"[{"machine":"local","key":"mac-tab","front":{"machine":"vm-1","key":"cloud-tab","workspace":"cloud-ws"}}]"#.utf8)
        defaults.set(legacyJSON, forKey: CloudFrontedChats.defaultsKey)

        let fronts = CloudFrontedChats()
        fronts.defaults = { defaults }
        fronts.restore()
        #expect(fronts.front(of: mac) == front)
        #expect(fronts.front(forCloudTab: front.tab) == front)

        let changed = fronts.updateMetadata(
            forCloudTab: front.tab,
            session: "sess-123",
            host: "registry:reg-1",
            surface: 42,
            title: "Simple Math Calculation"
        )
        #expect(changed)
        #expect(!fronts.updateMetadata(forCloudTab: front.tab, session: "", host: nil, surface: 0, title: ""),
                "empty/zero values must not overwrite persisted metadata or rewrite defaults")

        let relaunched = CloudFrontedChats()
        relaunched.defaults = { defaults }
        relaunched.restore()
        let restored = try #require(relaunched.front(of: mac))
        #expect(restored.session == "sess-123")
        #expect(restored.host == "registry:reg-1")
        #expect(restored.surface == 42)
        #expect(restored.title == "Simple Math Calculation")
    }

    @Test func leaseMachineNamesAreHiddenInNoticesAndFallbackTitles() {
        #expect(CloudFrontedChatAvailability.displayMachineName("lease-lease_1j3_818c3f9a") == nil)
        #expect(CloudFrontedChatAvailability.displayMachineName("LEASE-LEASE_abc") == nil)
        #expect(CloudFrontedChatAvailability.displayMachineName("lease-review-box") == "lease-review-box")
        #expect(CloudFrontedChatAvailability.displayMachineName("  ") == nil)
        #expect(CloudFrontedChatAvailability.displayMachineName("devbox") == "devbox")

        #expect(CloudFrontedChatAvailability.state(
            machineName: "lease-lease_1j3_818c3f9a", hasSession: true, status: .paused, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: true, listed: true
        ) == .paused(machine: "Cloud machine"))

        #expect(CloudFrontedChatAvailability.state(
            machineName: "lease-lease_1j3_818c3f9a", hasSession: false, status: nil, resuming: false,
            connected: false, linkEnded: false, liveTabMissing: false,
            signedIn: true, restoring: false, listLoaded: false, listed: false
        ) == .connecting(machine: nil))
    }

    @Test func pausedFrontedCloudChatResolvesOfflineHostAndTitleWithoutDaemonConnection() throws {
        let services = MachineIconTests.services()
        let machineID = "vm_paused_fronted_1"
        let cloudSession = CloudTestLink.session(id: machineID, status: .paused, name: "lease-lease_1j3_818c3f9a", mainWork: services.mainWork)
        defer { cloudSession.disconnect() }
        services.machines.add(cloudSession)

        // Add a local Mac tab that fronts the paused Cloud chat.
        var page = TabSnapshot(surface: 1, kind: .conversation, title: "about:blank", url: "about:blank")
        page.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:local-mac", session: nil, harness: nil))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [page])])
        services.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let macTab = try #require(services.daemon.store.tab(surface: 1))
        let macKey = AgentTabKey(machine: services.daemon.machineID, key: macTab.id)
        let persistedFront = CloudFrontedChats.Front(
            machine: machineID,
            key: "cloud-tab-1",
            workspace: "cloud-ws-1",
            session: "sess-cloud-1",
            host: "registry:reg-paused",
            surface: 9,
            title: "Simple Math Calculation"
        )
        services.agentTabs.frontedChats.front(macKey, with: persistedFront)

        // While paused and disconnected (no live tree on the Cloud daemon), the fronted chat still resolves
        // its record, daemon, remote machine ID, remote host (with CloudSavedChat), and persisted title.
        let offline = try #require(CloudFrontedChats.offlineChat(for: persistedFront.tab, services: services))
        #expect(offline.record.session == "sess-cloud-1")
        #expect(offline.record.host == "registry:reg-paused")
        #expect(offline.surface == 9)
        #expect(offline.daemon === cloudSession.daemon)

        #expect(services.agentTabs.record(for: persistedFront.tab)?.record.session == "sess-cloud-1")
        #expect(services.agentTabs.daemon(for: persistedFront.tab) === cloudSession.daemon)
        #expect(services.agentTabs.remoteMachineID(of: persistedFront.key, machine: machineID) == machineID)
        let remoteHost = try #require(services.agentTabs.host(for: persistedFront.tab) as? AgentTabRemoteHost)
        #expect(remoteHost.session == "sess-cloud-1")
        #expect(remoteHost.cloudMachineID == machineID)
        #expect(remoteHost.savedChat != nil)
        #expect(remoteHost.liveTreeLoaded != nil)
        #expect(remoteHost.readCapabilities != nil)

        #expect(CloudFrontedChats.fallbackTitle(for: macTab, services: services) == "Simple Math Calculation")

        // Without a persisted title, a lease-prefixed machine name collapses to "Cloud Chat" instead of leaking.
        let untitledFront = CloudFrontedChats.Front(machine: machineID, key: "cloud-tab-2", workspace: "cloud-ws-2")
        services.agentTabs.frontedChats.front(macKey, with: untitledFront)
        #expect(CloudFrontedChats.fallbackTitle(for: macTab, services: services) == "Cloud Chat")
    }

    @Test func multipleMacTabsFrontingOneCloudTabResolveDeterministicallyAndReturnAllMacs() {
        let fronts = CloudFrontedChats()
        let macB = AgentTabKey(machine: "local", key: "mac-b")
        let macA = AgentTabKey(machine: "local", key: "mac-a")
        let frontA = CloudFrontedChats.Front(machine: "vm-1", key: "cloud-tab", workspace: "cloud-ws", session: "sess-a")
        let frontB = CloudFrontedChats.Front(machine: "vm-1", key: "cloud-tab", workspace: "cloud-ws", session: "sess-b")
        fronts.front(macB, with: frontB)
        fronts.front(macA, with: frontA)
        #expect(fronts.macs(showing: frontA.tab) == [macA, macB])
        #expect(fronts.mac(showing: frontA.tab) == macA)
        #expect(fronts.front(forCloudTab: frontA.tab) == frontA)
    }

    @Test func reconcileSyncsTitleChangesWithoutRedrawingConnectedMachine() {
        let base = CloudFrontedChatMachineSnapshot(
            listLoaded: true, listed: true, signedIn: true, restoring: false, hasSession: true,
            status: .running, linkPhase: nil, linkEnded: nil, resuming: false, connected: true,
            liveTabListRevision: 1, liveTabs: ["cloud-tab": true], liveTitles: ["cloud-tab": "Initial"]
        )
        let renamed = CloudFrontedChatMachineSnapshot(
            listLoaded: true, listed: true, signedIn: true, restoring: false, hasSession: true,
            status: .running, linkPhase: nil, linkEnded: nil, resuming: false, connected: true,
            liveTabListRevision: 1, liveTabs: ["cloud-tab": true], liveTitles: ["cloud-tab": "Renamed"]
        )
        var synced: [String] = [], redrawn: [String] = []
        CloudFrontedChatAvailability.reconcile(
            previous: ["vm-1": base],
            current: ["vm-1": renamed],
            clearAutoRetry: { _ in },
            dropMissingLiveTabs: { _, _ in },
            dropDeletedSeededTabs: { _ in },
            redrawMachine: { redrawn.append($0) },
            syncTitles: { synced.append($0) }
        )
        #expect(synced == ["vm-1"])
        #expect(redrawn.isEmpty)
    }
}
