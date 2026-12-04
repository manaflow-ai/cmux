import AppKit
import CmuxNextDaemon
import CmuxNextTabs
import Testing
@testable import CmuxNextApp

/// A tab close (`TabContentCache.release`, then `AgentTabStore.releaseIfGone`) and a tab id resolve read the
/// agent tab maps' indexes, never every key or alias of the session: the release's alias removal, its "is this
/// store still used", and the bare-id resolve of a provisional id once walked whole maps per close (12.8% of a
/// live sample at 1,200 workspaces). Each close here also checks that the index answers are the answers the
/// old walks gave, through adds, two aliases for one id, an alias on another machine that outlives its tab,
/// a machine-less alias, one store under many keys, and one id on two machines.
@MainActor @Suite(.serialized)
struct AgentTabCloseReadsIndexesTests {
    private static let host = "install:this-mac"
    private static let forked = "forked-machine"

    /// `count` workspaces of one listed chat each on this Mac's store, and `tracked` closed-out agent tabs
    /// (`t-i`, no longer listed) that hold state: a session, the store, and aliases.
    private static func session(workspaces count: UInt64, tracked: Int) -> (AppServices, AgentTabStore, String, DaemonStore) {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.agentTabs.localHost = host
        let store = services.machines.local.store
        store.apply(snapshot: DaemonTree(workspaces: (1...count).map { id in
            var chat = TabSnapshot(surface: SurfaceID(rawValue: id * 10 + 1), kind: .conversation, title: "Fix the build", url: "about:blank")
            chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: "s-\(id)", harness: "claude"))
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [chat])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(id)", screens: [screen])
        }))
        let tabs = services.agentTabs
        let machine = services.machines.local.machineID
        for i in 0..<tracked {
            let real = AgentTabKey(machine: machine, key: "t-\(i)")
            tabs.sessions[real] = "s-t-\(i)"
            tabs.track(real.key, in: store, machine: machine)
            tabs.aliases[AgentTabKey(machine: machine, key: "p-\(i)")] = real.key                     // its provisional id
            if i % 3 == 0 { tabs.aliases[AgentTabKey(machine: machine, key: "q-\(i)")] = real.key }    // a second alias for one id
            if i % 4 == 0 { tabs.aliases[AgentTabKey(machine: "", key: "n-\(i)")] = real.key }          // a machine-less alias
            if i % 5 == 0 { tabs.aliases[AgentTabKey(machine: forked, key: "f-\(i)")] = real.key }      // another machine's alias: outlives the close
            if i % 6 == 0 { tabs.sessions[AgentTabKey(machine: forked, key: real.key)] = "s-f-\(i)" }   // the same id on a second machine
        }
        return (services, tabs, machine, store)
    }

    /// Counts the walks of every key of the maps a close and a resolve read.
    private static func counting(_ tabs: AgentTabStore, _ walks: MapWalks) {
        let count = { [walks] in walks.calls += 1 }
        tabs.views.walked = count; tabs.sessions.walked = count; tabs.tabStores.walked = count
        tabs.aliases.walked = count; tabs.remoteAliases.walked = count; tabs.newTabPages.walked = count
    }

    private static func stopCounting(_ tabs: AgentTabStore) {
        tabs.views.walked = nil; tabs.sessions.walked = nil; tabs.tabStores.walked = nil
        tabs.aliases.walked = nil; tabs.remoteAliases.walked = nil; tabs.newTabPages.walked = nil
    }

    /// Closes the first 20 tracked tabs one by one; returns the map walks each close made.
    private static func closeTwenty(workspaces: UInt64, tracked: Int) -> [Int] {
        let (services, tabs, machine, store) = session(workspaces: workspaces, tracked: tracked)
        var perClose: [Int] = []
        for i in 0..<20 {
            let walks = MapWalks()
            counting(tabs, walks)
            walks.calls = 0 // the hook's own write ran `newTabPages`' didSet, which lists its pages
            services.cache.release("t-\(i)")
            #expect(tabs.tabKey("p-\(i)") == AgentTabKey(machine: "", key: "p-\(i)"), "no state answers to a closed tab's provisional id")
            perClose.append(walks.calls)
            stopCounting(tabs)
            checkClosed(i, tabs, machine)
            let sampled = [i] + Array(stride(from: i + 1, to: tracked, by: max(1, tracked / 25)))
            checkIndexesMatchWalks(tabs, store, ids: sampled.flatMap { ["t-\($0)", "p-\($0)", "q-\($0)", "n-\($0)", "f-\($0)"] } + ["tab_nowhere"])
            for j in sampled.dropFirst() { checkOpen(j, tabs, machine) }
        }
        return perClose
    }

    /// A close by id releases the id on every machine that holds state for it and that no tree lists
    /// (`releaseIfGone`): here this Mac and, for every sixth tab, the forked machine too.
    private static func checkClosed(_ i: Int, _ tabs: AgentTabStore, _ machine: String) {
        let real = AgentTabKey(machine: machine, key: "t-\(i)")
        #expect(tabs.sessions[real] == nil && tabs.tabStores[real] == nil, "the close released tab t-\(i)'s state")
        #expect(tabs.sessions.keys(ofTab: real.key).isEmpty)
        #expect(tabs.aliases.keys(ofTab: "p-\(i)").isEmpty && tabs.aliases.keys(ofTab: "q-\(i)").isEmpty && tabs.aliases.keys(ofTab: "n-\(i)").isEmpty)
        let kept: Set<AgentTabKey> = i % 5 == 0 && i % 6 != 0 ? [AgentTabKey(machine: forked, key: "f-\(i)")] : []
        #expect(tabs.aliases.keys(naming: real.key) == kept, "only an alias of a machine the close did not release stays, as the walk kept it")
        #expect(tabs.tabKey(real.key) == AgentTabKey(machine: "", key: real.key), "a closed tab's id names no machine")
    }

    private static func checkOpen(_ j: Int, _ tabs: AgentTabStore, _ machine: String) {
        let real = AgentTabKey(machine: machine, key: "t-\(j)")
        #expect(tabs.tabKey("p-\(j)") == real, "an open tab's provisional id still names it")
        if j % 3 == 0 { #expect(tabs.tabKey("q-\(j)") == real) }
        #expect(tabs.tabKey(real.key) == (j % 6 == 0 ? AgentTabKey(machine: "", key: real.key) : real), "an id two machines hold names neither")
        #expect(tabs.tabKey(real.key, machine: machine) == real)
    }

    /// The index answers equal the walks the map's old code made, for every id the test knows.
    private static func checkIndexesMatchWalks(_ tabs: AgentTabStore, _ store: DaemonStore, ids: [String]) {
        let aliases = tabs.aliases, sessions = tabs.sessions
        for id in ids {
            #expect(sessions.hasKey(answering: id, aliases: aliases) == walkHasKey(sessions, id, aliases), "hasKey(answering: \(id))")
            #expect(aliases.keys(naming: id) == Set(aliases.entries.filter { $0.value == id }.map(\.key)), "keys(naming: \(id))")
            #expect(aliases.names(id, where: { $0.hasPrefix("q-") }) == (id.hasPrefix("q-") || aliases.entries.contains { $0.value == id && $0.key.key.hasPrefix("q-") }))
        }
        #expect(tabs.tabStores.keys(holding: ObjectIdentifier(store)) == Set(tabs.tabStores.entries.filter { $0.value === store }.map(\.key)))
    }

    /// `AgentTabMap.hasKey(answering:aliases:)` as it was: a walk of every key.
    private static func walkHasKey(_ map: AgentTabMap<String>, _ key: String, _ aliases: AgentTabMap<String>) -> Bool {
        map.entries.contains { entry in
            let made = entry.key
            if made.key == key || aliases[AgentTabKey(machine: made.machine, key: key)] == made.key || aliases[made] == key { return true }
            guard made.machine.isEmpty else { return false }
            return made.key == (aliases.onlyKey(ofTab: key).flatMap { aliases[$0] } ?? key)
        }
    }

    @Test func aCloseWalksNoMapAndKeepsEveryOtherTabsAnswers() {
        let small = Self.closeTwenty(workspaces: 20, tracked: 40)
        let large = Self.closeTwenty(workspaces: 200, tracked: 400)
        #expect(small.allSatisfy { $0 == 0 }, "a close in a session of 40 agent tabs walked a whole map: \(small)")
        #expect(large == small, "the walks of one close grew with the session: \(small) then \(large)")
    }

    /// A machine-less tab and an alias that names a released key keep the walk's answers through a release
    /// and a rewrite of one key to another store object.
    @Test func theIndexesFollowEveryWriteOfOneKey() {
        let (_, tabs, machine, store) = Self.session(workspaces: 3, tracked: 6)
        let loose = AgentTabKey(machine: "", key: "u-0")
        tabs.sessions[loose] = "s-u"
        tabs.aliases[AgentTabKey(machine: machine, key: "p-u")] = "u-0"
        tabs.aliases[AgentTabKey(machine: machine, key: "p-gone")] = "t-gone" // names a key nothing holds
        let other = DaemonStore()
        tabs.tabStores[AgentTabKey(machine: machine, key: "t-1")] = other // the same key, now another store
        let ids = ["u-0", "p-u", "p-gone", "t-gone", "t-1", "p-1"]
        Self.checkIndexesMatchWalks(tabs, store, ids: ids)
        #expect(tabs.tabStores.keys(holding: ObjectIdentifier(other)) == [AgentTabKey(machine: machine, key: "t-1")])
        #expect(!tabs.tabStores.keys(holding: ObjectIdentifier(store)).contains(AgentTabKey(machine: machine, key: "t-1")))
        tabs.aliases[AgentTabKey(machine: machine, key: "p-u")] = "t-2" // an alias rewritten to another id
        #expect(tabs.aliases.keys(naming: "u-0").isEmpty)
        Self.checkIndexesMatchWalks(tabs, store, ids: ids + ["t-2"])
        tabs.release("u-0")
        #expect(tabs.sessions[loose] == nil)
        Self.checkIndexesMatchWalks(tabs, store, ids: ids + ["t-2"])
    }
}

@MainActor private final class MapWalks {
    var calls = 0
}
