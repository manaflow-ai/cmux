import CmuxNextDaemon
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Foundation
import os
import Testing

/// Which tab each pane of a helper is, and what became of a tab (PROTOCOL.md, "Tabs that last"): `gone` is said only
/// when the daemon says so of a tab this helper was given; any doubt is `unknown`.
@MainActor @Suite(.serialized)
struct RemoteLayerHelperTabsTests {
    typealias Stand = RemoteLayerPaneSessionTests
    typealias Message = RemoteLayerMessage

    /// The daemon's part (`closed.lookup`): where each tab is, nil while it is away, and what it was asked.
    nonisolated final class Daemon: Sendable {
        private let state = OSAllocatedUnfairLock<(tabs: [String: String]?, asked: [[String]])>(initialState: ([:], []))
        var tabs: [String: String]? {
            get { state.withLock { $0.tabs } }
            set { state.withLock { $0.tabs = newValue } }
        }
        var asked: [[String]] { state.withLock { $0.asked } }
        func find(_ tabs: [String]) -> [String: String]? {
            state.withLock { state in
                state.asked.append(tabs)
                return state.tabs.map { known in Dictionary(uniqueKeysWithValues: tabs.map { ($0, known[$0] ?? "unknown") }) }
            }
        }
    }

    static func standing(_ id: String?) -> RemoteLayerHelperStanding { RemoteLayerHelperStanding(id: id) }

    static let greeting = Message.hello(.init(geometry: .init(width: 640, height: 360, screenX: 0, screenY: 0, scale: 2),
                                              appearance: .init(dark: true, background: "#222222", foreground: "#eeeeee", accent: "#ff0088"),
                                              focused: false, active: true))

    static func panes(_ daemon: Daemon) -> RemoteLayerPanes {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        panes.findTabs = { daemon.find($0) }
        return panes
    }

    static func runtime(_ panes: RemoteLayerPanes, helper: String? = "TEAM.watch", preview: RemoteLayerHelperSigner? = nil,
                        clock: any Clock<Duration> = ContinuousClock()) -> (RemoteLayerHelperRuntime, Stand.StandInLauncher) {
        let launcher = Stand.StandInLauncher(preview: preview, standing: standing(helper))
        let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher, clock: clock)
        runtime.owner = panes
        launcher.keep(panes)
        return (runtime, launcher)
    }

    static func identity(_ place: RemoteLayerTabIdentity.Place, incognito: Bool = false) -> RemoteLayerTabIdentity {
        let identity = RemoteLayerTabIdentity()
        identity.set(place)
        identity.isIncognito = { incognito }
        return identity
    }

    static func ready(version: Int = 2) -> Message { .ready(.init(version: version, pid: 0, name: "Watch")) }

    /// Opens a pane per tab of `tabs`, by its surface id, and answers the helper that got them.
    static func open(_ runtime: RemoteLayerHelperRuntime, _ launcher: Stand.StandInLauncher, _ tabs: [String: RemoteLayerTabIdentity],
                     version: Int = 2) async throws -> Stand.StandInHelper {
        for (id, identity) in tabs.sorted(by: { $0.key < $1.key }) {
            let pane = try await runtime.registerSurface(id: id, identity: identity, onMessage: { _ in }, onClose: { _ in })
            pane.channel.send(greeting)
        }
        let helper = try #require(launcher.helpers.first)
        helper.send(ready(version: version))
        return helper
    }

    static func opens(_ helper: Stand.StandInHelper) -> [String: Message.SurfaceOpen] {
        helper.messages.reduce(into: [:]) { opens, message in if case .surfaceOpen(let open) = message { opens[open.id] = open } }
    }

    private static var questions: UInt64 = 0
    /// What cmux answers `helper` about `links`.
    static func ask(_ helper: Stand.StandInHelper, _ links: [String]) async throws -> [String: String] {
        questions += 1
        let id = questions
        helper.send(.tabsCheck(.init(id: id, links: links)))
        func answer() -> [String: String]? {
            helper.messages.lazy.compactMap { if case .tabsStatus(let status) = $0, status.id == id { status.tabs } else { nil } }.first
        }
        try await Stand.until { answer() != nil }
        #expect(answer()?.keys.sorted() == Set(links).sorted(), "every link asked about is answered")
        return try #require(answer())
    }

    /// Two tabs of one process are two ids; after a crash the next process gets each tab's again.
    @Test func eachPaneIsToldItsTabAgainAfterACrash() async throws {
        let clock = ManualClock(), (runtime, launcher) = Self.runtime(Self.panes(Daemon()), clock: clock)
        try await runtime.startInBackground()
        defer { runtime.stop() }
        let first = try await Self.open(runtime, launcher, ["one": Self.identity(.tab("tab_1", lasting: true)), "two": Self.identity(.tab("tab_2", lasting: true))])
        try await Stand.until { Self.opens(first).count == 2 }
        #expect(Self.opens(first).mapValues(\.instance) == ["one": "tab_1", "two": "tab_2"])
        #expect(Self.opens(first)["one"]?.link == "cmux://tab/tab_1")
        #expect(Self.opens(first)["one"]?.temporary == nil)
        #expect(first.messages.contains { if case .hello(let hello) = $0 { hello.tabs == true } else { false } })

        launcher.exit(.signaled(11))
        try await Stand.until { clock.sleeperDeadlines.contains { $0.offset == .seconds(1) } }
        clock.advance(by: .seconds(1))
        try await Stand.until { launcher.helpers.count == 2 && runtime.isRunning }
        let second = try #require(launcher.helpers.last)
        second.send(Self.ready())
        try await Stand.until { Self.opens(second).count == 2 }
        #expect(Self.opens(second).mapValues(\.instance) == ["one": "tab_1", "two": "tab_2"])
    }

    /// The daemon makes the tab after the pane shows: the helper hears of the pane once its id is known, and of what
    /// happened in it meanwhile after that.
    @Test func aPaneOpensOnceItsTabHasItsID() async throws {
        let identity = Self.identity(.creating), (runtime, launcher) = Self.runtime(Self.panes(Daemon()))
        let pane = try await runtime.registerSurface(id: "one", identity: identity, onMessage: { _ in }, onClose: { _ in })
        defer { runtime.stop() }
        pane.channel.send(Self.greeting)
        pane.channel.send(.ping(.init(seq: 9)))
        let helper = try #require(launcher.helpers.first)
        helper.send(Self.ready())
        // The answer to a question comes after all that was sent before it.
        _ = try await Self.ask(helper, [])
        #expect(Self.opens(helper).isEmpty)
        identity.set(.tab("tab_new", lasting: true))
        try await Stand.until { helper.messages.last == .surface(id: "one", message: .ping(.init(seq: 9))) }
        #expect(Self.opens(helper)["one"]?.instance == "tab_new")
        #expect(helper.messages.count { $0.type == "surface.open" } == 1)
    }

    /// A tab whose id never comes opens without one.
    @Test func aPaneNeverWaitsForever() async throws {
        let clock = ManualClock(), (runtime, launcher) = Self.runtime(Self.panes(Daemon()), clock: clock)
        defer { runtime.stop() }
        let helper = try await Self.open(runtime, launcher, ["one": Self.identity(.creating)])
        try await Stand.until { clock.sleeperDeadlines.contains { $0.offset == RemoteLayerHelperRuntime.tabTimeout } }
        #expect(Self.opens(helper).isEmpty)
        clock.advance(by: RemoteLayerHelperRuntime.tabTimeout)
        try await Stand.until { Self.opens(helper).count == 1 }
        #expect(Self.opens(helper)["one"]?.instance == nil && Self.opens(helper)["one"]?.link == nil)
    }

    /// An incognito tab, another machine's and one of this app only are not said to be a tab that lasts.
    @Test func aTabThatDoesNotLastHasNoIDOrLink() async throws {
        let daemon = Daemon(), panes = Self.panes(daemon), (runtime, launcher) = Self.runtime(panes)
        defer { runtime.stop() }
        let helper = try await Self.open(runtime, launcher, ["app": Self.identity(.appOnly), "far": Self.identity(.tab("tab_far", lasting: false)),
                                                            "incognito": Self.identity(.tab("tab_9", lasting: true), incognito: true)])
        try await Stand.until { Self.opens(helper).count == 3 }
        #expect(Self.opens(helper).values.allSatisfy { $0.instance == nil && $0.link == nil })
        #expect(Self.opens(helper).mapValues(\.temporary) == ["app": nil, "far": nil, "incognito": "incognito"])
        daemon.tabs = ["tab_9": "gone", "tab_far": "gone"]
        #expect(try await Self.ask(helper, ["cmux://tab/tab_9", "cmux://tab/tab_far"]) == ["cmux://tab/tab_9": "unknown", "cmux://tab/tab_far": "unknown"])
        #expect(panes.helperTabs.given(to: "TEAM.watch").isEmpty)
    }

    /// Open, closed but back with Cmd-Shift-T under the same id, and gone once the daemon says nothing can bring it back.
    @Test func aHelperHearsWhereItsTabsAre() async throws {
        let daemon = Daemon(), (runtime, launcher) = Self.runtime(Self.panes(daemon))
        defer { runtime.stop() }
        let helper = try await Self.open(runtime, launcher, ["one": Self.identity(.tab("tab_1", lasting: true)), "two": Self.identity(.tab("tab_2", lasting: true))])
        try await Stand.until { Self.opens(helper).count == 2 }
        let links = ["cmux://tab/tab_1", "cmux://tab/tab_2"]
        for (one, two) in [("open", "open"), ("open", "reopenable"), ("open", "open"), ("reopenable", "gone")] {
            daemon.tabs = ["tab_1": one, "tab_2": two]
            #expect(try await Self.ask(helper, links) == [links[0]: one, links[1]: two])
        }
        // A word this cmux does not know is no answer.
        daemon.tabs = ["tab_1": "archived"]
        #expect(try await Self.ask(helper, links) == [links[0]: "unknown", links[1]: "unknown"])
    }

    /// The daemon says `gone` of every tab: the helper still hears nothing of another cmux's, or of another helper's.
    @Test func anothersTabsAreUnknown() async throws {
        let daemon = Daemon(), panes = Self.panes(daemon)
        let (runtime, launcher) = Self.runtime(panes), (other, otherLauncher) = Self.runtime(panes, helper: "TEAM.other")
        defer { runtime.stop(); other.stop() }
        let helper = try await Self.open(runtime, launcher, ["one": Self.identity(.tab("tab_1", lasting: true))])
        let stranger = try await Self.open(other, otherLauncher, ["one": Self.identity(.tab("tab_2", lasting: true))])
        try await Stand.until { Self.opens(helper).count == 1 && Self.opens(stranger).count == 1 }
        daemon.tabs = ["tab_1": "gone", "tab_2": "gone"]
        let links = ["cmux://tab/tab_1", "cmux://tab/tab_2", "cmux-nightly://tab/tab_1", "tab_1", "https://cmux.com"]
        let answer = try await Self.ask(helper, links)
        #expect(answer == [links[0]: "gone", links[1]: "unknown", links[2]: "unknown", links[3]: "unknown", links[4]: "unknown"])
        #expect(try await Self.ask(stranger, links)[links[0]] == "unknown")
        #expect(daemon.asked == [["tab_1"], ["tab_2"]], "the daemon is asked only about the asker's own")
    }

    /// The daemon does not answer: nothing is gone.
    @Test func aDaemonThatIsAwayKnowsNothing() async throws {
        let daemon = Daemon(), (runtime, launcher) = Self.runtime(Self.panes(daemon))
        defer { runtime.stop() }
        let helper = try await Self.open(runtime, launcher, ["one": Self.identity(.tab("tab_1", lasting: true))])
        try await Stand.until { Self.opens(helper).count == 1 }
        daemon.tabs = nil
        #expect(try await Self.ask(helper, ["cmux://tab/tab_1"]) == ["cmux://tab/tab_1": "unknown"])
        #expect(daemon.asked == [["tab_1"]])
        // The app's connection before the daemon is up.
        let link = CloudAPIDaemonLink()
        #expect(await RemoteLayerPanes.findTabs(link: link)(["tab_1"]) == nil)
    }

    /// A new build in Preview is told no tab, and nothing about the ones the person's build was given.
    @Test func aBuildInPreviewIsToldNothing() async throws {
        let daemon = Daemon(), panes = Self.panes(daemon)
        panes.helperTabs.give("tab_1", to: "TEAM.watch")
        let build = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: "aa", path: "/x")
        let (runtime, launcher) = Self.runtime(panes, preview: build)
        defer { runtime.stop() }
        let helper = try await Self.open(runtime, launcher, ["one": Self.identity(.tab("tab_1", lasting: true))])
        try await Stand.until { Self.opens(helper).count == 1 }
        let open = try #require(Self.opens(helper)["one"])
        #expect(open.temporary == "preview" && open.instance == nil && open.link == nil)
        daemon.tabs = ["tab_1": "gone"]
        #expect(try await Self.ask(helper, ["cmux://tab/tab_1"]) == ["cmux://tab/tab_1": "unknown"])
        #expect(daemon.asked.isEmpty)
    }

    /// A version 1 helper has no `surface.open`: it opens as it always did, at once, and is told no tab.
    @Test func aVersion1HelperOpensAsBefore() async throws {
        let (runtime, launcher) = Self.runtime(Self.panes(Daemon()))
        defer { runtime.stop() }
        let pane = try await runtime.registerSurface(id: "one", identity: Self.identity(.creating), onMessage: { _ in }, onClose: { _ in })
        pane.channel.send(Self.greeting)
        let helper = try #require(launcher.helpers.first)
        helper.send(Self.ready(version: 1))
        try await Stand.until { runtime.ready != nil }
        pane.channel.send(.ping(.init(seq: 1)))
        try await Stand.until { helper.messages.last == .ping(.init(seq: 1)) }
        #expect(!helper.messages.contains { $0.type == "surface.open" })
    }

    /// The tabs a helper was given are kept for the next launch of cmux, newest last, and no more than the limit.
    @Test func theTabsAHelperWasGivenOutliveCmux() throws {
        let suite = "cmux-helper-tabs-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tabs = RemoteLayerHelperTabs(defaults: defaults)
        for tab in 0...RemoteLayerHelperTabs.limit { tabs.give("tab_\(tab)", to: "TEAM.watch") }
        tabs.give("tab_7", to: "TEAM.watch")
        tabs.give("tab_7", to: "TEAM.other")
        let next = RemoteLayerHelperTabs(defaults: defaults)
        #expect(next.given(to: "TEAM.watch").count == RemoteLayerHelperTabs.limit)
        #expect(next.given(to: "TEAM.watch").first == "tab_1" && next.given(to: "TEAM.watch").last == "tab_\(RemoteLayerHelperTabs.limit)")
        #expect(next.given(to: "TEAM.other") == ["tab_7"])
        #expect(next.given(to: "TEAM.none").isEmpty)
    }
}
