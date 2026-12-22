import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxNextSettings
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Foundation
import os
import Testing

/// Each tab of a helper is an instance with an id, a link and values of its own (PROTOCOL.md, "Instances and storage"):
/// they stay through a restart, a crash and a rebuild, and no helper reads another's.
@MainActor @Suite(.serialized)
struct RemoteLayerHelperStorageTests {
    typealias Stand = RemoteLayerPaneSessionTests
    typealias Message = RemoteLayerMessage
    typealias Scope = RemoteLayerStorageScope

    /// The daemon's part, in memory.
    nonisolated final class Kept: Sendable {
        private let state = OSAllocatedUnfairLock<(values: [Scope: [String: RemoteLayerJSON]], refused: Int, writes: Int)>(initialState: ([:], 0, 0))

        subscript(helper: String, tab: String?) -> [String: RemoteLayerJSON]? {
            state.withLock { $0.values[Scope(helper: RemoteLayerHelperStanding.daemonKey(helper), tab: tab)] }
        }
        var writes: Int { state.withLock { $0.writes } }
        /// The next `count` requests find no daemon.
        func goAway(for count: Int) { state.withLock { $0.refused = count } }
        private func reach() throws(RemoteLayerStorageBackend.Refusal) {
            let away = state.withLock { state in
                guard state.refused > 0 else { return false }
                state.refused -= 1
                return true
            }
            if away { throw .unavailable }
        }

        var backend: RemoteLayerStorageBackend {
            .init(open: { scope async throws(RemoteLayerStorageBackend.Refusal) in
                try self.reach()
                return .init(values: self.state.withLock { $0.values[scope] ?? [:] }, directory: "/kept/\(scope.helper)/\(scope.tab ?? "shared")")
            }, write: { scope, changes async throws(RemoteLayerStorageBackend.Refusal) in
                try self.reach()
                self.state.withLock { state in
                    state.writes += 1
                    for (key, value) in changes { state.values[scope, default: [:]][key] = value == .null ? nil : value }
                }
            }, delete: { helper async throws(RemoteLayerStorageBackend.Refusal) in
                try self.reach()
                self.state.withLock { state in state.values = state.values.filter { $0.key.helper != helper } }
            })
        }
    }

    static func standing(_ key: String?) -> RemoteLayerHelperStanding {
        var standing = RemoteLayerHelperStanding()
        standing.storage = key
        return standing
    }

    static func tab(_ id: String) -> RemoteLayerTabIdentity {
        let identity = RemoteLayerTabIdentity()
        identity.set(.tab(id, lasting: true))
        return identity
    }

    static let greeting = Message.hello(.init(geometry: .init(width: 640, height: 360, screenX: 0, screenY: 0, scale: 2),
                                              appearance: .init(dark: true, background: "#222222", foreground: "#eeeeee", accent: "#ff0088"),
                                              focused: false, active: true))

    /// A runtime that keeps what its helper, whose storage key is `key`, saves in `kept`.
    static func runtime(_ kept: Kept, key: String? = "helper", launcher: Stand.StandInLauncher? = nil, clock: any Clock<Duration> = ContinuousClock())
        -> (RemoteLayerHelperRuntime, Stand.StandInLauncher) {
        let launcher = launcher ?? Stand.StandInLauncher(standing: standing(key))
        let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher, clock: clock)
        runtime.storage = RemoteLayerHelperStorage(backend: kept.backend, retries: [.zero, .zero])
        return (runtime, launcher)
    }

    static func ready(storage: Bool? = true, version: Int = 2) -> Message {
        var ready = Message.Ready(version: version, pid: 0, name: "Watch")
        ready.storage = storage
        return .ready(ready)
    }

    static func opens(_ helper: Stand.StandInHelper) -> [String: Message.SurfaceOpen] {
        helper.messages.reduce(into: [:]) { opens, message in if case .surfaceOpen(let open) = message { opens[open.id] = open } }
    }

    static func results(_ helper: Stand.StandInHelper) -> [Message.StorageResult] {
        helper.messages.compactMap { message in
            switch message {
            case .storageResult(let result), .surface(_, .storageResult(let result)): result
            default: nil
            }
        }
    }

    static func set(_ id: UInt64, _ changes: [String: RemoteLayerJSON], scope: Message.StorageScope = .instance) -> Message {
        .storageSet(.init(id: id, scope: scope, changes: changes))
    }

    /// Two tabs of one process keep two states; after a crash the next process gets each tab's back, under the same id.
    @Test func eachTabKeepsItsOwnStateThroughACrash() async throws {
        let kept = Kept(), clock = ManualClock()
        let (runtime, launcher) = Self.runtime(kept, clock: clock)
        try await runtime.startInBackground()
        defer { runtime.stop() }
        for id in ["one", "two"] {
            let pane = try await runtime.registerSurface(id: id, identity: Self.tab("tab_\(id)"), onMessage: { _ in }, onClose: { _ in })
            pane.channel.send(Self.greeting)
        }
        let first = try #require(launcher.helpers.first)
        first.send(Self.ready())
        try await Stand.until { Self.opens(first).count == 2 }
        #expect(Self.opens(first)["one"]?.instance == "tab_one")
        #expect(Self.opens(first)["one"]?.link == "cmux://tab/tab_one")
        #expect(Self.opens(first)["one"]?.storage?.persistent == true)
        #expect(Self.opens(first)["one"]?.storage?.directory != Self.opens(first)["two"]?.storage?.directory)
        let types = first.messages.map(\.type)
        #expect(try #require(types.firstIndex(of: "storage")) < #require(types.firstIndex(of: "surface.open")), "what tabs share comes first")

        first.send(.surface(id: "one", message: Self.set(1, ["count": 1])))
        first.send(.surface(id: "two", message: Self.set(2, ["count": 2])))
        first.send(Self.set(3, ["theme": "dark"], scope: .shared))
        try await Stand.until { Self.results(first).count == 3 }
        #expect(Self.results(first).allSatisfy { $0.code == nil })

        launcher.exit(.signaled(11))
        try await Stand.until { clock.sleeperDeadlines.contains { $0.offset == .seconds(1) } }
        clock.advance(by: .seconds(1))
        try await Stand.until { launcher.helpers.count == 2 && runtime.isRunning }
        let second = try #require(launcher.helpers.last)
        second.send(Self.ready())
        try await Stand.until { Self.opens(second).count == 2 }
        #expect(Self.opens(second).mapValues(\.instance) == ["one": "tab_one", "two": "tab_two"])
        #expect(Self.opens(second)["one"]?.storage?.values == ["count": 1])
        #expect(Self.opens(second)["two"]?.storage?.values == ["count": 2])
        #expect(second.messages.contains { if case .storage(let shared) = $0 { shared.contents.values == ["theme": "dark"] } else { false } })
    }

    /// The daemon makes the tab after the pane shows: the helper hears of the pane once its id is known, and of what
    /// happened in it meanwhile after that.
    @Test func aPaneOpensOnceItsTabHasItsID() async throws {
        let kept = Kept(), identity = RemoteLayerTabIdentity()
        identity.set(.creating)
        let (runtime, launcher) = Self.runtime(kept)
        let pane = try await runtime.registerSurface(id: "one", identity: identity, onMessage: { _ in }, onClose: { _ in })
        defer { runtime.stop() }
        pane.channel.send(Self.greeting)
        pane.channel.send(.ping(.init(seq: 9)))
        let helper = try #require(launcher.helpers.first)
        helper.send(Self.ready())
        try await Stand.until { helper.messages.contains { $0.type == "storage" } }
        #expect(Self.opens(helper).isEmpty)
        identity.set(.tab("tab_new", lasting: true))
        try await Stand.until { helper.messages.last == .surface(id: "one", message: .ping(.init(seq: 9))) }
        #expect(Self.opens(helper)["one"]?.instance == "tab_new")
    }

    /// A helper cannot name another's storage: the same message from another helper, in the same tab, is about its own.
    @Test func oneHelperNeverReadsAnothers() async throws {
        let kept = Kept()
        for key in ["TEAM.a\na", "TEAM.b\nb"] {
            let (runtime, launcher) = Self.runtime(kept, key: key)
            let pane = try await runtime.registerSurface(id: "s", identity: Self.tab("tab_one"), onMessage: { _ in }, onClose: { _ in })
            pane.channel.send(Self.greeting)
            let helper = try #require(launcher.helpers.first)
            helper.send(Self.ready())
            try await Stand.until { Self.opens(helper).count == 1 }
            #expect(Self.opens(helper)["s"]?.storage?.values == [:])
            helper.send(.surface(id: "s", message: Self.set(1, ["who": .string(key)])))
            helper.send(Self.set(2, ["who": .string(key)], scope: .shared))
            // A pane it does not show: nothing is written.
            helper.send(.surface(id: "other", message: Self.set(3, ["who": .string(key)])))
            try await Stand.until { Self.results(helper).count == 3 }
            #expect(Self.results(helper).first { $0.id == 3 }?.code == "not_persistent")
            runtime.stop()
        }
        for key in ["TEAM.a\na", "TEAM.b\nb"] {
            #expect(kept[key, "tab_one"] == ["who": .string(key)])
            #expect(kept[key, nil] == ["who": .string(key)])
        }
    }

    /// A new build in Preview is not the person's helper yet: it starts empty, and saves nothing over what is there.
    @Test func aBuildInPreviewSeesAndSavesNothing() async throws {
        let kept = Kept()
        try await kept.backend.write(Scope(helper: RemoteLayerHelperStanding.daemonKey("helper"), tab: "tab_one"), ["count": 7])
        let build = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: "aa", path: "/x")
        let (runtime, launcher) = Self.runtime(kept, launcher: Stand.StandInLauncher(preview: build, standing: Self.standing("helper")))
        let pane = try await runtime.registerSurface(id: "s", identity: Self.tab("tab_one"), onMessage: { _ in }, onClose: { _ in })
        defer { runtime.stop() }
        pane.channel.send(Self.greeting)
        let helper = try #require(launcher.helpers.first)
        helper.send(Self.ready())
        try await Stand.until { Self.opens(helper).count == 1 }
        let storage = Self.opens(helper)["s"]?.storage
        #expect(storage == .init(persistent: false, reason: "preview"))
        #expect(Self.opens(helper)["s"]?.instance == "tab_one", "it still is that tab")
        helper.send(.surface(id: "s", message: Self.set(1, ["count": 0])))
        try await Stand.until { Self.results(helper).count == 1 }
        #expect(Self.results(helper).first?.code == "not_persistent")
        #expect(kept["helper", "tab_one"] == ["count": 7])
    }

    /// A tab of this app only has no id that lasts: nothing is kept under one that would never be found again.
    @Test func aTabWithNoLastingIDKeepsNothing() async throws {
        let kept = Kept()
        let (runtime, launcher) = Self.runtime(kept)
        let pane = try await runtime.registerSurface(id: "s", identity: RemoteLayerTabIdentity(), onMessage: { _ in }, onClose: { _ in })
        defer { runtime.stop() }
        pane.channel.send(Self.greeting)
        let helper = try #require(launcher.helpers.first)
        helper.send(Self.ready())
        try await Stand.until { Self.opens(helper).count == 1 }
        #expect(Self.opens(helper)["s"]?.storage == .init(persistent: false, reason: "no_instance"))
        #expect(Self.opens(helper)["s"]?.link == nil)
    }

    /// A helper built with an SDK from before storage gets the messages it always got, at once.
    @Test func anOlderHelperOpensAsBefore() async throws {
        let kept = Kept(), identity = RemoteLayerTabIdentity()
        identity.set(.creating)
        let (runtime, launcher) = Self.runtime(kept)
        let pane = try await runtime.registerSurface(id: "s", identity: identity, onMessage: { _ in }, onClose: { _ in })
        defer { runtime.stop() }
        pane.channel.send(Self.greeting)
        let helper = try #require(launcher.helpers.first)
        helper.send(Self.ready(storage: nil))
        try await Stand.until { Self.opens(helper).count == 1 }
        let open = try #require(Self.opens(helper)["s"])
        #expect(open.instance == nil && open.link == nil && open.storage == nil)
        #expect(!helper.messages.contains { $0.type == "storage" })
    }

    /// A version 1 helper has no `surface.open`: its one pane's come in a `storage` message, and it saves with no id.
    @Test func aVersion1HelperGetsItsPanesInAMessage() async throws {
        let kept = Kept()
        let (runtime, launcher) = Self.runtime(kept)
        let pane = try await runtime.registerSurface(id: "s", identity: Self.tab("tab_one"), onMessage: { _ in }, onClose: { _ in })
        pane.channel.send(Self.greeting)
        let helper = try #require(launcher.helpers.first)
        helper.send(Self.ready(version: 1))
        func stores() -> [Message.Storage] { helper.messages.compactMap { if case .storage(let storage) = $0 { storage } else { nil } } }
        try await Stand.until { stores().count == 2 }
        #expect(stores().map(\.scope) == [.shared, .instance])
        #expect(stores().last?.instance == "tab_one" && stores().last?.link == "cmux://tab/tab_one")
        helper.send(Self.set(1, ["count": 3]))
        try await Stand.until { Self.results(helper).count == 1 }
        #expect(kept["helper", "tab_one"] == ["count": 3])
        pane.channel.close()
    }

    /// What a helper saves as it is told to quit is kept, and the tab's next process gets it.
    @Test func theLastChangesOfAQuittingHelperAreKept() async throws {
        let kept = Kept()
        let (runtime, launcher) = Self.runtime(kept)
        let service = try #require(runtime.storage)
        let pane = try await runtime.registerSurface(id: "s", identity: Self.tab("tab_one"), onMessage: { _ in }, onClose: { _ in })
        pane.channel.send(Self.greeting)
        let helper = try #require(launcher.helpers.first)
        helper.send(Self.ready())
        try await Stand.until { Self.opens(helper).count == 1 }
        runtime.stop()
        try await Stand.until { helper.messages.contains(.quit) }

        let (next, relauncher) = Self.runtime(kept)
        next.storage = service
        let again = try await next.registerSurface(id: "t", identity: Self.tab("tab_one"), onMessage: { _ in }, onClose: { _ in })
        defer { next.stop() }
        again.channel.send(Self.greeting)
        let successor = try #require(relauncher.helpers.first)
        successor.send(Self.ready())
        try await Stand.until { Self.opens(successor).count == 1 }
        helper.send(.surface(id: "s", message: Self.set(1, ["draft": "last words"])))
        try await Stand.until { kept["helper", "tab_one"] == ["draft": "last words"] }
        let changed = Message.surface(id: "t", message: .storageChanged(.init(scope: .instance, changes: ["draft": "last words"])))
        try await Stand.until { successor.messages.contains(changed) }
        #expect(!successor.messages.contains { $0.type == "surface.close" })
    }

    /// The daemon restarts: a write waits for it. One that stays away: the pane opens, says so, and writes nothing.
    @Test func aDaemonThatComesBackLosesNothing() async throws {
        let kept = Kept(), scope = Scope(helper: "h", tab: "tab_one")
        let service = RemoteLayerHelperStorage(backend: kept.backend, retries: [.zero, .zero])
        kept.goAway(for: 2)
        #expect(await withCheckedContinuation { answer in service.write(scope, ["a": 1], from: nil) { answer.resume(returning: $0) } } == nil)
        #expect(kept.writes == 1)
        kept.goAway(for: 3)
        let refusal = await withCheckedContinuation { answer in service.write(scope, ["a": 2], from: nil) { answer.resume(returning: $0) } }
        #expect(refusal == .unavailable)
        #expect(kept.writes == 1)
    }

    /// The daemon answers after the panes stopped waiting: what tabs share reaches the helper then, and saves.
    @Test func sharedStorageThatOpensLateReachesTheHelper() async throws {
        let clock = ManualClock(), kept = Kept(), gate = Gate()
        var backend = kept.backend
        let open = backend.open
        backend.open = { scope async throws(RemoteLayerStorageBackend.Refusal) in
            await gate.wait()
            return try await open(scope)
        }
        let run = RemoteLayerRunStorage(handle: .init(fd: -1, pid: 0, standing: Self.standing("helper")),
                                        service: RemoteLayerHelperStorage(backend: backend), clock: clock)
        var told: [RemoteLayerRunStorage.Contents] = []
        run.send = { if case .storage(let storage) = $0 { told.append(storage.contents) }; return true }
        run.openShared()
        try await Stand.until { !clock.sleeperDeadlines.isEmpty }
        clock.advance(by: RemoteLayerRunStorage.openTimeout)
        try await Stand.until { told.count == 1 }
        #expect(told.first?.persistent == false)
        gate.open()
        try await Stand.until { told.count == 2 }
        #expect(told.last?.persistent == true)
        #expect(run.take(Self.set(1, ["theme": "dark"], scope: .shared)))
        try await Stand.until { kept["helper", nil] == ["theme": "dark"] }
    }

    /// Holds requests until it opens.
    nonisolated final class Gate: Sendable {
        private let state = OSAllocatedUnfairLock<(open: Bool, waiting: [CheckedContinuation<Void, Never>])>(initialState: (false, []))
        func wait() async {
            await withCheckedContinuation { waiter in
                let now = state.withLock { state in
                    if !state.open { state.waiting.append(waiter) }
                    return state.open
                }
                if now { waiter.resume() }
            }
        }
        func open() {
            let waiting = state.withLock { state in
                state.open = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for waiter in waiting { waiter.resume() }
        }
    }

    /// A tab whose id never comes opens after ``RemoteLayerRunStorage/openTimeout``, with storage that keeps nothing.
    @Test func aPaneNeverWaitsForever() async throws {
        let clock = ManualClock(), identity = RemoteLayerTabIdentity()
        identity.set(.creating)
        let run = RemoteLayerRunStorage(handle: .init(fd: -1, pid: 0, standing: Self.standing("helper")),
                                        service: RemoteLayerHelperStorage(backend: Kept().backend), clock: clock)
        var opened: (String?, RemoteLayerRunStorage.Contents)?
        run.open("s", identity: identity) { opened = ($0, $1) }
        try await Stand.until { clock.sleeperDeadlines.contains { $0.offset == RemoteLayerRunStorage.openTimeout } }
        #expect(opened == nil)
        clock.advance(by: RemoteLayerRunStorage.openTimeout)
        try await Stand.until { opened != nil }
        #expect(opened?.0 == nil)
        #expect(opened?.1 == .init(persistent: false, reason: "unavailable"))
        identity.set(.appOnly)
    }
}

extension RemoteLayerHelperStorageTests {
    private static func signer(_ cdhash: String, team: String? = nil, path: String = "/Applications/Watch.app", identifier: String = "dev.watch")
        -> RemoteLayerHelperSigner {
        .init(identifier: identifier, teamID: team, cdhash: cdhash, path: path)
    }

    /// A build of a helper made on this Mac has a new signature each time; the person's Add names the helper, and what
    /// it saved stays under that. An app of another developer put in its place finds nothing.
    @Test func aRebuildKeepsTheKeyAndAnotherAppHasItsOwn() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let first = await approvals.add(Self.signer("aa"), name: "Watch")
        #expect(await approvals.retrust(Self.signer("bb"))?.storageKey == first.storageKey, "Use This Build")
        #expect(await approvals.add(Self.signer("cc"), name: "Watch").storageKey == first.storageKey, "added again")
        let signed = await approvals.add(Self.signer("ee", team: "TEAM1"), name: "Watch")
        #expect(signed.storageKey == first.storageKey, "its developer signs it now")
        #expect(await approvals.add(Self.signer("ff", team: "TEAM1", path: "/opt/Watch.app"), name: "Watch").storageKey == first.storageKey, "moved")
        let theirs = await approvals.add(Self.signer("11", team: "TEAM2", path: "/opt/Watch.app"), name: "Watch")
        #expect(theirs.storageKey != first.storageKey, "another team's app under the same identifier")
        let local = await approvals.add(Self.signer("22", path: "/opt/Watch.app"), name: "Watch")
        #expect(local.storageKey != theirs.storageKey, "an unsigned claim of a signed helper's identifier")
        // Back at the path the first, unsigned one was added from: its old key is the signed helper's now.
        let again = RemoteLayerHelperApprovals(storage: .memory())
        _ = await again.add(Self.signer("aa"), name: "Watch")
        let release = await again.add(Self.signer("bb", team: "TEAM1"), name: "Watch")
        #expect(release.storageKey == first.storageKey)
        #expect(await again.add(Self.signer("cc"), name: "Watch").storageKey != release.storageKey)
        let other = RemoteLayerHelperApprovals(storage: .memory())
        _ = await other.add(Self.signer("aa"), name: "Watch")
        #expect(await other.add(Self.signer("bb", identifier: "dev.other"), name: "Other").storageKey != first.storageKey, "another app at its path")
    }

    private final class NoActions: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    /// The command's reply, or the refusal's code: the router throws a reply that carries an error.
    private static func remove(_ panes: RemoteLayerPanes, _ params: [String: JSONValue]) async -> JSONValue {
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: NoActions(), configuration: .init(requestDeadline: .seconds(30)))
        router.register(RemoteLayerControlMethods.make(panes, appBundle: URL(filePath: "/none"), caller: { _ in nil }, open: { _, _ in [:] }))
        switch await router.handle(ControlRequest(id: "1", method: "remoteLayer.helpers.remove", params: params)) {
        case .success(let reply): return reply
        case .failure(let refusal): return .object(["code": .string(refusal.code)])
        }
    }

    /// Removing a helper keeps what it saved, for the day it is added again; only the person's choice in Settings
    /// deletes it, and only that helper's.
    @Test func removingKeepsWhatItSavedUnlessThePersonSaysOtherwise() async throws {
        let kept = Kept(), panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        panes.storageBackend = kept.backend
        let watch = await panes.approvals.add(Self.signer("aa"), name: "Watch")
        for key in [watch.storageKey, "other"] {
            for tab in ["tab_one", nil] {
                try await kept.backend.write(Scope(helper: RemoteLayerHelperStanding.daemonKey(key), tab: tab), ["a": 1])
            }
        }
        // A command says `delete`: refused, and the helper is still added.
        #expect(await Self.remove(panes, ["helper": "Watch", "data": "delete"])["code"] == "person_only")
        #expect(await panes.approvals.all().count == 1)
        #expect(await Self.remove(panes, ["helper": "Watch"])["data"] == "kept")
        #expect(kept[watch.storageKey, "tab_one"] == ["a": 1])

        #expect(await panes.approvals.add(Self.signer("bb"), name: "Watch").storageKey == watch.storageKey)
        // No daemon to delete it: the helper stays in the list, where the person can ask again.
        kept.goAway(for: 1)
        panes.storage.setRetries([])
        #expect(await Self.remove(panes, ["helper": "Watch", "data": "delete", "origin": "user"])["code"] == "unavailable")
        #expect(await panes.approvals.all().count == 1)
        #expect(await Self.remove(panes, ["helper": "Watch", "data": "delete", "origin": "user"])["data"] == "deleted")
        #expect(kept[watch.storageKey, "tab_one"] == nil && kept[watch.storageKey, nil] == nil)
        #expect(kept["other", "tab_one"] == ["a": 1] && kept["other", nil] == ["a": 1])
    }
}
