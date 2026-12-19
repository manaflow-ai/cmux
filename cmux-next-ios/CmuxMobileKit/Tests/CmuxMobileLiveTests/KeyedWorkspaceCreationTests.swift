import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// A new agent workspace over a link that drops mid-create (Aziz, 2026-12-04: "Couldn't create a
/// workspace on Aziz's MacBook Pro (NIGHTLY)" over a relay that kept going quiet). The creates are
/// keyed, so the one sent again on the channel that comes back makes no second workspace, and the
/// workspace a lost create left behind is closed once the link is back.
@MainActor
@Suite(.serialized) struct KeyedWorkspaceCreationTests {
    /// The Mac's daemon, shared by every channel the phone opens to it: its mutation ledger
    /// replays a keyed create, as cmux-tui's does (`workspace_create.rs`, `conversation_tabs.rs`).
    final class FakeDaemon: @unchecked Sendable {
        enum Answer { case reply(Data), drop, withhold }
        private let lock = NSLock()
        /// Made workspaces by key: their id and whether their tab was made.
        private var workspaces: [(key: String, id: Int, tab: Bool)] = []
        private var ledger: [String: Data] = [:]
        private var lines: [[String: Any]] = []
        /// Commands whose next arrival the daemon applies and then the link drops (no reply).
        var dropAfterApplying: Set<String> = []
        /// Commands whose next arrival the daemon applies and never answers, the channel standing
        /// (a relay that went quiet); `onWithhold` runs then.
        var withholdAfterApplying: Set<String> = []
        var onWithhold: (@Sendable () -> Void)?
        /// Commands answered "database is locked" this many more times.
        var lockedFor: [String: Int] = [:]
        /// The lane refuses keyed creates (an older Mac's cmux-mobile-host).
        var refusesKeys = false
        /// The Mac starts a tab's chat from its first message (`agent-session-start-app-tab-v1`);
        /// without it the phone starts the chat first, then makes the workspace.
        var appTabStart = true
        /// The first list after a tab is made drops the link (the list a create reads its new
        /// workspace from); background lists before it are answered.
        var dropListAfterTab = false
        private var tabMade = false

        var created: [(key: String, id: Int, tab: Bool)] { lock.withLock { workspaces } }
        var sent: [[String: Any]] { lock.withLock { lines } }
        func sent(_ cmd: String) -> [[String: Any]] { sent.filter { $0["cmd"] as? String == cmd } }

        func answer(_ request: Data) -> Answer? {
            // Every line gets a reply (a v2 line too, as the other suites' daemons do).
            guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
                  let id = object["id"] as? String else { return nil }
            let cmd = object["cmd"] as? String ?? ""
            return lock.withLock { () -> Answer? in
                lines.append(object)
                func line(_ body: String) -> Answer { .reply(Data(#"{"id":"\#(id)",\#(body)}"#.utf8) + Data([0x0A])) }
                if let left = lockedFor[cmd], left > 0 {
                    lockedFor[cmd] = left - 1
                    return line(#""ok":false,"error":"database is locked""#)
                }
                if refusesKeys, cmd == "create-workspace" || cmd == "new-conversation-tab", object["mutation_id"] != nil {
                    return line(#""ok":false,"error":"\#(cmd) does not take key, mutation_id, origin from a phone","error_code":"forbidden""#)
                }
                let replyBody: String
                switch cmd {
                case "identify":
                    let appTab = appTabStart ? #","agent-session-start-app-tab-v1""# : ""
                    replyBody = #""ok":true,"data":{"app":"cmux-tui","protocol":12,"capabilities":["agent-session-start-v1"\#(appTab)]}"#
                case "list-workspaces":
                    replyBody = #""ok":true,"data":\#(tree())"#
                case "create-workspace":
                    let mutation = (object["mutation_id"] as? String).map { "w:\($0)" }
                    if let mutation, let stored = ledger[mutation] {
                        replyBody = String(decoding: stored, as: UTF8.self).replacingOccurrences(of: #""replayed":false"#, with: #""replayed":true"#)
                    } else {
                        let key = object["key"] as? String ?? "auto-\(workspaces.count + 1)"
                        let made = 100 + workspaces.count
                        workspaces.append((key, made, false))
                        replyBody = #""ok":true,"data":{"workspace":\#(made),"key":"\#(key)","replayed":false}"#
                        if let mutation { ledger[mutation] = Data(replyBody.utf8) }
                    }
                case "new-conversation-tab":
                    let target = object["workspace"] as? Int ?? -1
                    let mutation = (object["mutation_id"] as? String).map { "t:\($0)" }
                    if let mutation, let stored = ledger[mutation] {
                        replyBody = String(decoding: stored, as: UTF8.self)
                    } else if let index = workspaces.firstIndex(where: { $0.id == target }) {
                        workspaces[index].tab = true
                        replyBody = #""ok":true,"data":{"surface":\#(target * 10),"replayed":false}"#
                        if let mutation { ledger[mutation] = Data(replyBody.utf8) }
                    } else {
                        replyBody = #""ok":false,"error":"no workspace \#(target)""#
                    }
                case "close-workspace":
                    workspaces.removeAll { $0.key == object["key"] as? String }
                    replyBody = #""ok":true,"data":{}"#
                default:
                    replyBody = #""ok":true,"data":{}"#
                }
                if cmd == "new-conversation-tab", dropListAfterTab { tabMade = true }
                if cmd == "list-workspaces", dropListAfterTab, tabMade {
                    dropListAfterTab = false
                    tabMade = false
                    return .drop
                }
                if dropAfterApplying.remove(cmd) != nil { return .drop }
                if withholdAfterApplying.remove(cmd) != nil { onWithhold?(); return .withhold }
                return line(replyBody)
            }
        }

        /// wk1 (the folder /Users/me/src/app) and every workspace made: one with its tab holds the
        /// unbound chat, an empty one has no screen yet.
        private func tree() -> String {
            var rows = [#"{"id":1,"key":"wk1","name":"app","screens":[{"active":true,"active_pane":4,"panes":[{"id":4,"active_tab":0,"tabs":[{"surface":10,"kind":"pty","title":"zsh","dead":false,"terminal_id":"t10","cwd":"/Users/me/src/app"}]}]}]}"#]
            for made in workspaces {
                let tabs = made.tab
                    ? #"[{"surface":\#(made.id * 10),"kind":"conversation","title":"","conversation":{"agent_session":{"host":"install:x"}}}]"#
                    : "[]"
                rows.append(#"{"id":\#(made.id),"key":"\#(made.key)","name":"app","screens":[{"active":true,"active_pane":\#(made.id),"panes":[{"id":\#(made.id),"active_tab":0,"tabs":\#(tabs)}]}]}"#)
            }
            return #"{"workspaces":[\#(rows.joined(separator: ","))]}"#
        }
    }

    /// A daemon channel that answers through `daemon` and ends when the daemon drops it.
    final class FakeChannel: LinkChannel, @unchecked Sendable {
        let id: UInt32
        private let daemon: FakeDaemon
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator

        init(id: UInt32, daemon: FakeDaemon) {
            self.id = id
            self.daemon = daemon
            (inbox, continuation) = AsyncStream.makeStream()
            iterator = inbox.makeAsyncIterator()
        }

        func send(_ data: Data) async throws {
            for request in data.split(separator: 0x0A) {
                switch daemon.answer(Data(request)) {
                case .reply(let line): continuation.yield(line)
                case .drop: continuation.finish()
                case .withhold, nil: break
                }
            }
        }

        func receive() async throws -> Data? { await iterator.next() }
        func close(code: String, reason: String) async { continuation.finish() }
    }

    final class Hold: @unchecked Sendable { var hub: AcpmuxHub? }
    let hold = Hold()

    /// A dialer whose dials wait while `held` (a redial that hasn't come back yet), and whose links
    /// leave their probes unanswered while `silent` (a relay that went quiet; the link has not closed).
    final class GatedDialer: MacLinkDialer, @unchecked Sendable {
        private let lock = NSLock()
        private var isHeld = false
        private var isSilent = false
        var held: Bool {
            get { lock.withLock { isHeld } }
            set { lock.withLock { isHeld = newValue } }
        }
        var silent: Bool {
            get { lock.withLock { isSilent } }
            set { lock.withLock { isSilent = newValue } }
        }
        func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
            let waitDeadline169 = ContinuousClock.now + .seconds(60)
            while held, ContinuousClock.now < waitDeadline169 { try await Task.sleep(for: .milliseconds(10)) } // test: holds the dial until the test releases it (polls the flag)
            if held { Issue.record("timed out after 60 s waiting for: held") }
            return QuietLink(MockMacLink(transport: transport), dialer: self)
        }
    }

    /// A mock link whose pings wait while its dialer is `silent`.
    final class QuietLink: MacLink, @unchecked Sendable {
        let base: MockMacLink
        let dialer: GatedDialer
        init(_ base: MockMacLink, dialer: GatedDialer) {
            self.base = base
            self.dialer = dialer
        }
        var transport: CmuxMobileTransport.TransportKind { base.transport }
        var states: AsyncStream<LinkState> { base.states }
        var connectedPath: LinkPathKind? { base.connectedPath }
        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            try await base.openChannel(service: service, args: args)
        }
        func ping() async throws -> UInt32 {
            let waitDeadline189 = ContinuousClock.now + .seconds(60)
            while dialer.silent, ContinuousClock.now < waitDeadline189 { try await Task.sleep(for: .milliseconds(10)) } // test: a quiet relay that holds the ping until the test releases it (polls the flag)
            if dialer.silent { Issue.record("timed out after 60 s waiting for: dialer.silent") }
            return try await base.ping()
        }
        func close() async { await base.close() }
    }

    /// A backend linked to `daemon`; a lost channel is replaced at once, as the coordinator binds
    /// a new one on the same link (`WorkspaceSync.onChannelLost`), unless `rebinds` is false.
    func connected(_ daemon: FakeDaemon, rebinds: Bool = true,
                   dialer: any MacLinkDialer = MockDialer(fail: false)) async throws -> (LiveWorkspaceCreationBackend, WorkspaceSync) {
        let controller = LinkController(transport: .wireGuard, dialer: dialer, accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        let owner = MockMacLink()
        final class Serial: @unchecked Sendable { var next: UInt32 = 1 }
        let serial = Serial()
        if rebinds {
            sync.onChannelLost = { [weak sync] _ in
                serial.next += 2
                let next = FakeChannel(id: serial.next, daemon: daemon)
                Task { @MainActor in await sync?.bind(next, macID: "m", owner: owner) }
            }
        }
        await sync.bind(FakeChannel(id: serial.next, daemon: daemon), macID: "m", owner: owner)
        let hub = AcpmuxHub()
        // A Mac without the app tab start: the phone starts the chat (harnesses, session/new) first.
        let agents = daemon.appTabStart ? AgentChatsLiveTests.acpmux(AgentChatsLiveTests.Seen())
            : NoFolderAgentStartTests.acpmux(NoFolderAgentStartTests.Seen())
        await hub.bind(try await agents.openChannel(service: "acpmux", args: [:]))
        hold.hub = hub
        return (LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub), sync)
    }

    func request(_ key: String = UUID().uuidString.lowercased()) -> NewWorkspaceRequest {
        NewWorkspaceRequest(macID: "m", directory: "/Users/me/src/app", start: .agent(""), creationKey: key)
    }

    func placeholder(_ request: NewWorkspaceRequest) -> Workspace {
        WorkspaceCreator.placeholder(for: request, existing: ["app"])
    }

    @Test func theCreatesAreKeyedByTheCreation() async throws {
        let daemon = FakeDaemon()
        let (backend, _) = try await connected(daemon)
        let asked = request()
        let made = try await backend.create(asked, placeholder: placeholder(asked))
        #expect(made.id == asked.creationKey)
        let create = try #require(daemon.sent("create-workspace").first)
        #expect(create["key"] as? String == asked.creationKey)
        #expect(create["mutation_id"] as? String == asked.creationKey)
        #expect(create["origin"] as? String == LiveWorkspaceCreationBackend.creationOrigin)
        let tab = try #require(daemon.sent("new-conversation-tab").first)
        #expect(tab["mutation_id"] as? String == "\(asked.creationKey)-tab")
        #expect(tab["origin"] as? String == LiveWorkspaceCreationBackend.creationOrigin)
        #expect(daemon.created.count == 1)
    }

    /// The link drops after the Mac made the workspace, before its answer: the create goes again
    /// on the channel that comes back, the Mac replays it, and there is one workspace with its tab.
    @Test func aCreateWhoseAnswerWasLostIsSentAgainAndMakesOneWorkspace() async throws {
        let daemon = FakeDaemon()
        daemon.dropAfterApplying = ["create-workspace"]
        let (backend, _) = try await connected(daemon)
        let asked = request()
        let made = try await backend.create(asked, placeholder: placeholder(asked))
        #expect(made.id == asked.creationKey)
        #expect(daemon.sent("create-workspace").count == 2)
        #expect(Set(daemon.sent("create-workspace").compactMap { $0["mutation_id"] as? String }) == [asked.creationKey])
        #expect(daemon.created.count == 1)
        #expect(daemon.created.first?.tab == true)
    }

    @Test func aTabWhoseAnswerWasLostIsSentAgainAndMakesOneTab() async throws {
        let daemon = FakeDaemon()
        daemon.dropAfterApplying = ["new-conversation-tab"]
        let (backend, _) = try await connected(daemon)
        let asked = request()
        let made = try await backend.create(asked, placeholder: placeholder(asked))
        #expect(made.tabs.count == 1)
        #expect(daemon.sent("new-conversation-tab").count == 2)
        #expect(daemon.created.count == 1)
    }

    @Test func aBusyMacIsAskedAgain() async throws {
        let daemon = FakeDaemon()
        daemon.lockedFor = ["create-workspace": 2]
        let (backend, _) = try await connected(daemon)
        let asked = request()
        _ = try await backend.create(asked, placeholder: placeholder(asked))
        #expect(daemon.sent("create-workspace").count == 3)
        #expect(daemon.created.count == 1)
    }

    /// The link drops and stays down: the create fails as a lost connection that Retry may send
    /// again; Retry over the link that came back finishes the same workspace, never a second.
    @Test func aLinkThatStaysDownSaysSoAndRetryFinishesTheSameWorkspace() async throws {
        let daemon = FakeDaemon()
        daemon.dropAfterApplying = ["create-workspace"]
        let (backend, sync) = try await connected(daemon, rebinds: false)
        let asked = request()
        let failure = try await creationFailure {
            try await backend.create(asked, placeholder: placeholder(asked), deadline: .now + .milliseconds(300))
        }
        #expect(failure.kind == .lostConnection)
        #expect(failure.retrySafe)
        #expect(daemon.created.count == 1)
        #expect(daemon.created.first?.tab == false)
        // The link comes back; Retry is the same request.
        await sync.bind(FakeChannel(id: 9, daemon: daemon), macID: "m", owner: MockMacLink())
        let made = try await backend.create(asked, placeholder: placeholder(asked))
        #expect(daemon.created.map(\.key) == [made.id])
        #expect(daemon.created.first?.tab == true)
    }

    /// No Retry: the empty workspace the lost create left is closed once the link is back.
    @Test func aLostCreatesEmptyWorkspaceIsClosedWhenTheLinkIsBack() async throws {
        let daemon = FakeDaemon()
        daemon.dropAfterApplying = ["create-workspace"]
        let (backend, sync) = try await connected(daemon, rebinds: false)
        let asked = request()
        _ = try? await backend.create(asked, placeholder: placeholder(asked), deadline: .now + .milliseconds(300))
        #expect(daemon.created.count == 1)
        await sync.bind(FakeChannel(id: 11, daemon: daemon), macID: "m", owner: MockMacLink())
        try await waitUntil("the empty workspace closed") { daemon.created.isEmpty }
        #expect(daemon.created.isEmpty)
        #expect(daemon.sent("close-workspace").first?["key"] as? String == asked.creationKey)
    }

    /// An older Mac's lane refuses the keys: the create goes as before, unkeyed, and works.
    @Test func anOlderMacThatRefusesTheKeysStillGetsTheWorkspace() async throws {
        let daemon = FakeDaemon()
        daemon.refusesKeys = true
        let (backend, _) = try await connected(daemon)
        let asked = request()
        let made = try await backend.create(asked, placeholder: placeholder(asked))
        #expect(made.id == "auto-1")
        #expect(daemon.created.count == 1)
        #expect(daemon.sent("create-workspace").last?["mutation_id"] == nil)
    }

    /// On an older Mac (no app tab start), a chat in a folder it has no workspace in goes to the Mac
    /// like any other: the phone refuses nothing first (T45, Aziz: "Everything should be allowed by
    /// default."). The Mac judges the folder (AnyFolderChatCreationTests).
    @Test func anOlderMacGetsAChatInAFolderItHasNoWorkspaceIn() async throws {
        let daemon = FakeDaemon()
        daemon.appTabStart = false
        let (backend, _) = try await connected(daemon)
        let asked = NewWorkspaceRequest(macID: "m", directory: "/Users/me/src/elsewhere", start: .agent(""))
        _ = try await backend.create(asked, placeholder: placeholder(asked))
        #expect(daemon.sent("create-workspace").count == 1)
        #expect(daemon.created.first?.tab == true)
    }

    /// The Mac made the workspace but stayed busy on its tab: no empty workspace is left on the
    /// Mac (it is closed once the phone sees it empty), and Retry is offered.
    @Test func aTabTheBusyMacNeverMadeLeavesNoEmptyWorkspace() async throws {
        let daemon = FakeDaemon()
        daemon.lockedFor = ["new-conversation-tab": 1_000]
        let (backend, _) = try await connected(daemon)
        let asked = request()
        let failure = try await creationFailure {
            try await backend.create(asked, placeholder: placeholder(asked), deadline: .now + .milliseconds(300))
        }
        #expect(failure.kind == .macBusy)
        #expect(failure.retrySafe)
        try await waitUntil("the empty workspace closed") { daemon.created.isEmpty }
        #expect(daemon.created.isEmpty)
        #expect(daemon.sent("close-workspace").first?["key"] as? String == asked.creationKey)
    }

    /// An older Mac (no keys) made the workspace but stayed busy on its tab: that workspace is
    /// closed at once, so the Retry it offers makes the only one, never a second.
    @Test func anOlderBusyMacsEmptyWorkspaceIsClosedBeforeRetryIsOffered() async throws {
        let daemon = FakeDaemon()
        daemon.refusesKeys = true
        daemon.lockedFor = ["new-conversation-tab": 1_000]
        let (backend, _) = try await connected(daemon)
        let asked = request()
        let failure = try await creationFailure {
            try await backend.create(asked, placeholder: placeholder(asked), deadline: .now + .milliseconds(300))
        }
        #expect(failure.kind == .macBusy)
        #expect(daemon.created.isEmpty)
        #expect(failure.retrySafe)
        daemon.lockedFor = [:]
        _ = try await backend.create(asked, placeholder: placeholder(asked))
        #expect(daemon.created.count == 1)
    }

    /// The first try's workspace closed, the Retry made another and lost its list: a second Retry
    /// finishes that one, never a third workspace.
    @Test func aSecondRetryAfterALostListFinishesTheWorkspaceTheFirstMade() async throws {
        let daemon = FakeDaemon()
        daemon.dropAfterApplying = ["create-workspace"]
        let (backend, sync) = try await connected(daemon, rebinds: false)
        let asked = request()
        _ = try? await backend.create(asked, placeholder: placeholder(asked), deadline: .now + .milliseconds(300))
        // The link comes back and the empty workspace of the first try is closed.
        await sync.bind(FakeChannel(id: 13, daemon: daemon), macID: "m", owner: MockMacLink())
        try await waitUntil("the empty workspace closed") { daemon.created.isEmpty }
        #expect(daemon.created.isEmpty)
        // Retry 1: the replay finds that workspace gone, so a new one is made with its tab; the
        // list after it (its second) drops the link.
        daemon.dropListAfterTab = true
        let lost = try await creationFailure {
            try await backend.create(asked, placeholder: placeholder(asked), deadline: .now + .milliseconds(500))
        }
        #expect(lost.kind == .lostConnection)
        #expect(lost.retrySafe)
        #expect(daemon.created.count == 1)
        // Retry 2 over the link that came back.
        await sync.bind(FakeChannel(id: 15, daemon: daemon), macID: "m", owner: MockMacLink())
        let made = try await backend.create(asked, placeholder: placeholder(asked))
        #expect(daemon.created.map(\.key) == [made.id])
        #expect(made.id != asked.creationKey)
    }

    /// A Mac without the app tab start: the chat starts, the workspace and its tab are made, and
    /// the link drops under the list. That is a lost connection with Retry, never "the Mac said:
    /// Not connected".
    @Test func aListTheDroppedLinkLostIsALostConnectionWithRetry() async throws {
        let daemon = FakeDaemon()
        daemon.appTabStart = false
        let (backend, _) = try await connected(daemon, rebinds: false)
        daemon.dropListAfterTab = true
        let asked = request()
        let failure = try await creationFailure {
            try await backend.create(asked, placeholder: placeholder(asked), deadline: .now + .milliseconds(500))
        }
        #expect(failure.kind == .lostConnection)
        #expect(failure.retrySafe)
        #expect(daemon.created.count == 1)
        #expect(daemon.created.first?.tab == true)
        #expect(backend.startedChats[asked.creationKey] != nil)
    }

    /// The relay goes quiet under the create: its answer comes too late, and the link is briefly
    /// not connected, then back on the same channel (the AFTER pair run, 2026-12-05: hostd stopped
    /// 25 s; the phone waited for a new channel that never came and said "dropped"). The create is
    /// sent again on that channel and the Mac answers with the workspace the first send made.
    @Test func aLateAnswerOverALinkThatCameBackOnTheSameChannelIsSentAgain() async throws {
        let daemon = FakeDaemon()
        let dialer = GatedDialer()
        let (backend, sync) = try await connected(daemon, rebinds: false, dialer: dialer)
        backend.creationReplyDeadline = .milliseconds(300)
        let link = backend.link
        daemon.withholdAfterApplying = ["create-workspace"]
        // The path goes dark: the probe fails, the link is kept as the standby beside a redial,
        // and neither the standby's probes nor the redial answer.
        daemon.onWithhold = {
            dialer.held = true
            dialer.silent = true
            Task { @MainActor in link.send(.probeFailed(generation: link.dialGeneration, reason: "probe timed out")) }
        }
        defer {
            dialer.silent = false
            dialer.held = false
        }
        let first = sync.daemon
        let asked = request()
        let creating = Task { try await backend.create(asked, placeholder: placeholder(asked), deadline: .now + .seconds(5)) }
        // The answer times out while the link is down.
        try await Task.sleep(for: .milliseconds(700)) // test: a window 400 ms past the 300 ms reply deadline; load only lengthens it
        #expect(!link.phase.isConnected)
        // The same link answers again (the standby is promoted, its channels as they were); the
        // redial never comes back, so no new channel comes.
        dialer.silent = false
        let made = try await creating.value
        #expect(link.phase.isConnected)
        #expect(sync.daemon === first)
        #expect(made.id == asked.creationKey)
        #expect(daemon.sent("create-workspace").count == 2)
        #expect(Set(daemon.sent("create-workspace").compactMap { $0["mutation_id"] as? String }) == [asked.creationKey])
        #expect(daemon.created.count == 1)
        #expect(daemon.created.first?.tab == true)
    }

    @Test func theMacsBusyAnswersAreAskedAgainAndItsRefusalsAreNot() {
        typealias Backend = LiveWorkspaceCreationBackend
        // hostd's full queue, the daemon's registry lock by code, and by message on an older daemon.
        #expect(Backend.isBusy(DaemonReplyError(message: "too many pending side requests", code: "busy")))
        #expect(Backend.isBusy(DaemonReplyError(message: "create workspace", code: "registry_busy")))
        #expect(Backend.isBusy(DaemonReplyError(message: "database is locked")))
        #expect(!Backend.isBusy(DaemonReplyError(message: "workspace key must be a lowercase UUID")))
        #expect(!Backend.isBusy(DaemonReplyError(message: "create-workspace does not take cwd from a phone", code: "forbidden")))
    }

    func creationFailure(_ body: () async throws -> Workspace) async throws -> WorkspaceCreationError {
        do {
            _ = try await body()
        } catch let error as WorkspaceCreationError {
            return error
        }
        Issue.record("the create did not fail")
        throw CancellationError()
    }
}
