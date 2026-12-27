@testable import CmuxNextDaemon
import Foundation
import CmuxNextCompat
import Testing

/// Showing a chat of another of the person's Macs (``AgentSessionShowOnly``).
@Suite(.timeLimit(.minutes(1))) struct AgentSessionShowOnlyTests {
    typealias Rule = AgentSessionShowOnly
    static let home = "/Users/sam"

    private static func waits(_ status: String?, _ folder: String?, home: String? = home, _ repository: Rule.Repository? = nil) -> Rule.Waits? {
        Rule.waits(.init(status: status, folder: folder, home: home, repository: repository))
    }

    @Test(arguments: [
        ("ready", nil), ("running", nil), ("waiting", nil), // these prove a live process
        ("idle", .asleep), ("closed", .asleep), ("disconnected", .asleep), ("working", .asleep), ("Ready", .asleep), ("", .asleep), (nil, .unknown),
    ] as [(String?, Rule.Waits?)]) func onlyAStatusOfALiveProcessOpens(status: String?, waits: Rule.Waits?) {
        #expect(Self.waits(status, "/Users/sam/fun/project") == waits)
    }

    @Test(arguments: [
        ("/Users/sam/fun/project", nil),
        ("/Users/sam/fun/project/", nil),
        ("/Users/sam/Documentation", nil), // a whole component, not a prefix
        ("/Users/sam/Library/Application Support/cmux", nil),
        ("/Users/sam/Documents/../fun", nil),
        ("/private/tmp/work", nil),
        ("/Users/kim/Documents/plan", nil), // that Mac's home, not this one's
        ("/Users/sam/Documents", .protectedFolder),
        ("/Users/sam/documents/plan", .protectedFolder),
        ("/users/SAM/DESKTOP/", .protectedFolder),
        ("/Users/sam/fun/../Downloads/x", .protectedFolder),
        ("/Users/sam//./Pictures/a", .protectedFolder),
        ("/Users/sam/Library/Mobile Documents/com~apple~CloudDocs/a", .protectedFolder),
        ("/System/Volumes/Data/Users/sam/Documents/a", .protectedFolder),
        ("/Volumes/Work/a", .protectedFolder),
        ("/Network/a", .protectedFolder),
        ("/", .protectedFolder), ("/..", .protectedFolder), ("/Users", .protectedFolder),
        ("/Users/sam", .protectedFolder), ("/Users/sam/", .protectedFolder),
        ("fun/project", .unknown), ("~/fun", .unknown), ("", .unknown), (nil, .unknown),
    ] as [(String?, Rule.Waits?)]) func aProtectedOrUnknownFolderWaits(folder: String?, waits: Rule.Waits?) {
        #expect(Self.waits("ready", folder) == waits)
    }

    @Test(arguments: [nil, "", "/", "Users/sam"] as [String?]) func anUnknownHomeWaits(home: String?) {
        #expect(Self.waits("ready", "/Users/sam/fun", home: home) == .unknown)
    }

    @Test(arguments: [
        (.none, nil), (.root("/Users/sam/fun/project"), nil),
        (.root("/Users/sam"), .protectedFolder), (.root("/users/sam/"), .protectedFolder), // the home folder kept in git
        (.root("/Users/sam/Documents/project"), .protectedFolder), // a link into a protected folder, resolved
        (.root(""), .unknown), (.unreadable, .unknown),
    ] as [(Rule.Repository, Rule.Waits?)]) func theRepositoryDecidesToo(repository: Rule.Repository, waits: Rule.Waits?) {
        #expect(Self.waits("running", "/Users/sam/fun/project", repository) == waits)
    }

    @Test(arguments: [
        ("/Users/sam/Library/Application Support/cmux/launch.json", "/Users/sam"), ("/Users/sam/x", "/Users/sam"),
        ("/Users/Shared/cmux/launch.json", nil), ("/Users/sam", nil), ("/Users/../root/x", nil), ("/var/root/x", nil), ("/opt/x/y", nil), (nil, nil),
    ] as [(String?, String?)]) func theHomeComesFromTheDaemonsOwnFiles(path: String?, home: String?) {
        #expect(Rule.home(holding: path) == home)
    }

    // MARK: On the wire

    /// One chat page on a stand-in: `status` lists the chat, `folder` is its folder.
    private final class Page: Sendable {
        let daemon: PresenceDaemon
        let reported = Mutex<[Rule.Waits?]>([])
        let attaches = StatusBox("taken")

        convenience init(status: String, folder: String = "/Users/sam/fun", capabilities: [String] = [], listing: @escaping @Sendable () -> Void = {},
                         git: @escaping @Sendable () -> [String: Any]) throws {
            try self.init(box: StatusBox(status), folder: folder, capabilities: capabilities, listing: listing, git: git)
        }

        init(box current: StatusBox, folder: String = "/Users/sam/fun", capabilities: [String] = [], listing: @escaping @Sendable () -> Void = {}, git: @escaping @Sendable () -> [String: Any]) throws {
            box = current
            let attaches = attaches
            daemon = try PresenceDaemon(capabilities: ["agent-session-attach-v1", "agent-session-presence-v1", "cloud_chat_relay.v1"] + capabilities) { request in
                switch (request["cmd"] ?? request["operation"]) as? String {
                case "identify":
                    return ["ok": true, "data": ["app": "cmux-tui", "protocol": 12, "generation": "boot-1", "launch_snapshot_path": "/Users/sam/Library/cmux/launch.json",
                                                 "capabilities": ["agent-session-attach-v1", "agent-session-presence-v1", "cloud_chat_relay.v1"] + capabilities] as [String: Any]]
                case "mobile-chat-sessions":
                    listing()
                    let live = current.value.withLock { $0 }
                    return ["ok": true, "data": ["sessions": request["status"] as? String == live ? [["id": Page.chat, "title": "plan", "state": live]] : [], "next_cursor": NSNull()] as [String: Any]]
                case "chat.list": return ["ok": true, "result": [["id": "other", "cwd": "/"], ["id": Page.chat, "title": "plan", "cwd": folder]]]
                case "git.status": return git()
                case "agent-session-attach" where attaches.value.withLock({ $0 }) == "refused": return ["ok": false, "error": "refused"]
                case "agent-session-attach" where attaches.value.withLock({ $0 }) != "taken": return ["ok": true, "data": ["session": ["sessionId": attaches.value.withLock { $0 }, "name": "plan"]]]
                default: return nil
                }
            }
        }

        final class StatusBox: Sendable {
            let value: Mutex<String>
            init(_ value: String) { self.value = Mutex(value) }
        }
        let box: StatusBox
        static let chat = "0199aaaa-0000-7000-8000-000000000001", other = "0199bbbb-0000-7000-8000-000000000002"
        static let tab = Rule.Tab(surface: 7, session: chat, generation: "boot-1")

        func count(_ command: String) -> Int { daemon.frames.filter { ($0["cmd"] ?? $0["operation"]) as? String == command }.count }
        func client(_ gate: Rule) -> AgentSessionAttachClient {
            let path = daemon.path
            return AgentSessionAttachClient(surface: 7, showOnly: AgentSessionShow(gate: gate, session: Page.chat)) { DaemonEndpoint(socketPath: path) }
        }
        func gate(recorded: String = Page.chat) -> Rule { Rule(tab: { Rule.Tab(surface: 7, session: recorded, generation: "boot-1") }) { [self] waits in reported.withLock { $0.append(waits) } } }
        var reports: [Rule.Waits?] { reported.withLock { $0 } }
    }

    private static let noRepository: @Sendable () -> [String: Any] = {
        ["ok": false, "error": ["code": "operation_failed", "message": "not a git repository", "details": ["code": "not_a_repository"]] as [String: Any]]
    }

    private static func attach(_ client: AgentSessionAttachClient) async throws {
        _ = try await client.attach(afterSeq: nil, beforeSeq: nil, limit: nil, kinds: nil) { _, _ in }
    }

    /// A cmux that can show a chat without an open is asked for just that, whatever the agent does; it needs no click.
    @Test func aNewerCmuxShowsWithoutAnOpen() async throws {
        let page = try Page(status: "idle", folder: "/Users/sam/Documents", capabilities: ["agent-session-visible-v1"], git: Self.noRepository)
        defer { page.daemon.stop() }
        let client = page.client(page.gate())
        try await Self.attach(client)
        try await client.typing(true)
        try await client.view(true)
        await client.close()
        let attach = try #require(page.daemon.frames.first { $0["cmd"] as? String == "agent-session-attach" })
        #expect(attach["visible"] as? Bool == false)
        #expect(page.count("mobile-chat-sessions") == 0 && page.count("agent-session-typing") == 0 && page.count("agent-session-view") == 0)
        #expect(page.reports == [nil])
    }

    @Test func aSleepingChatWaitsForTheClickAndOpensOnce() async throws {
        let page = try Page(status: "idle", git: Self.noRepository)
        defer { page.daemon.stop() }
        let gate = page.gate(), client = page.client(gate)
        let refusal = await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        #expect(refusal?.code == AgentSessionShow.waitsForShow)
        #expect(page.count("agent-session-attach") == 0 && page.reports == [.asleep])

        gate.open()
        try await Self.attach(client)
        try await Self.attach(client) // the page's second look on the same connection
        #expect(page.count("agent-session-attach") == 2)
        #expect(page.daemon.frames.filter { $0["cmd"] as? String == "agent-session-attach" }.allSatisfy { $0["visible"] == nil })
        await client.close()

        let next = page.client(gate) // a reconnect is judged again
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(next) }
        #expect(page.count("agent-session-attach") == 2)
        await next.close()
    }

    /// The click opens the chat once. An attach that fails uses it up: the page's own next try must not start the agent later.
    @Test func aFailedOpenEndsThePermissionOfTheClick() async throws {
        let page = try Page(status: "idle", git: Self.noRepository)
        defer { page.daemon.stop() }
        let gate = page.gate(), client = page.client(gate)
        page.attaches.value.withLock { $0 = "refused" }
        gate.open()
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        #expect(page.count("agent-session-attach") == 1)
        page.attaches.value.withLock { $0 = "taken" }
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        #expect(page.count("agent-session-attach") == 1 && page.reports.last == .asleep)
        await client.close()
    }

    @Test func aFailedConnectionEndsThePermissionOfTheClick() async throws {
        let page = try Page(status: "idle", git: Self.noRepository)
        defer { page.daemon.stop() }
        let gate = page.gate()
        gate.open()
        let gone = AgentSessionAttachClient(surface: 7, showOnly: AgentSessionShow(gate: gate, session: Page.chat)) { DaemonEndpoint(socketPath: "/tmp/cn-no-such.sock") }
        await #expect(throws: (any Error).self) { try await Self.attach(gone) }
        let next = page.client(gate)
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(next) }
        #expect(page.count("agent-session-attach") == 0)
        await next.close()
    }

    /// Off screen, or hidden and shown again before the page attached: the click is over.
    @Test(arguments: [true, false]) func theClickIsOverWhenTheTabLeavesTheScreen(shownAgain: Bool) async throws {
        let page = try Page(status: "idle", git: Self.noRepository)
        defer { page.daemon.stop() }
        let gate = Rule(tab: { Page.tab }, isShown: { shownAgain }) { _ in }, client = page.client(gate)
        gate.open()
        if shownAgain { gate.close() }
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        #expect(page.count("agent-session-attach") == 0)
        await client.close()
    }

    /// A shared read ends with the connection it ran on: another chat then asks on its own.
    @Test func aChatAsksOnItsOwnWhenTheSharedReadFailed() async throws {
        let dead = try Page(status: "ready", git: Self.noRepository), page = try Page(status: "ready", git: Self.noRepository)
        defer { page.daemon.stop() }
        let reads = AgentSessionShowReads(), served = AgentSessionAttachServed()
        let gone = try LineTransport(path: dead.daemon.path), live = try LineTransport(path: page.daemon.path)
        gone.start(onEvent: { _, _, _ in }, onClose: { _ in })
        live.start(onEvent: { _, _, _ in }, onClose: { _ in })
        dead.daemon.stop()
        gone.close()
        #expect(await reads.waits("other", from: AgentSessionShowReader(transport: gone, timeout: .seconds(2)), served) == .unknown)
        let own = await AgentSessionShowReader(transport: live, timeout: .seconds(2)).chats()
        #expect(own.status(of: Page.chat) == "ready" && own.folders[Page.chat] == "/Users/sam/fun")
        _ = await reads.waits(Page.chat, from: AgentSessionShowReader(transport: live, timeout: .seconds(2)), served)
        #expect(page.count("mobile-chat-sessions") == 6 && page.count("git.status") == 0, "no home folder: git is not asked")
        live.close()
    }

    @Test func aRunningChatOpensAtOnceAndIsReadAnewEachTime() async throws {
        let page = try Page(status: "running", git: Self.noRepository)
        defer { page.daemon.stop() }
        let client = page.client(page.gate())
        try await Self.attach(client)
        #expect(page.count("agent-session-attach") == 1 && page.count("git.status") == 1)
        page.box.value.withLock { $0 = "idle" }
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        #expect(page.count("agent-session-attach") == 1 && page.reports == [nil, .asleep])
        await client.close()
    }

    /// The answer says which chat it is. Where the tab has the chat's id, one of another id ends the connection.
    @Test func theAnswerOfAnotherChatIsRefused() async throws {
        let page = try Page(status: "ready", git: Self.noRepository)
        defer { page.daemon.stop() }
        page.attaches.value.withLock { $0 = Page.other }
        let client = page.client(page.gate())
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        page.attaches.value.withLock { $0 = Page.chat }
        try await Self.attach(client)
        #expect(page.count("identify") == 2, "a refused chat keeps its connection")
        await client.close()
    }

    /// acpmux finds a chat by an old name, an alias and the start of its id too. No read of an older cmux says which chat
    /// that is, not even one with that title, so the click opens it. Later the name can be another chat's: that one is refused.
    @Test(arguments: ["old-plan", "plan", "0199aaaa", "hub/plan"], [true, false])
    func aChatThatItsTabNamesOtherwiseShowsAndIsNoOtherLater(recorded: String, newer: Bool) async throws {
        let page = try Page(status: "ready", capabilities: newer ? ["agent-session-visible-v1"] : [], git: Self.noRepository)
        defer { page.daemon.stop() }
        page.attaches.value.withLock { $0 = Page.chat }
        let gate = page.gate(recorded: recorded), client = page.client(gate)
        if !newer {
            await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
            #expect(page.count("agent-session-attach") == 0 && page.reports == [.unknown])
            gate.open()
        }
        try await Self.attach(client)

        page.attaches.value.withLock { $0 = Page.other }
        gate.open()
        let refusal = await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        #expect(refusal?.code == AgentSessionShow.anotherChat)
        page.attaches.value.withLock { $0 = Page.chat }
        gate.open()
        try await Self.attach(client)
        await client.close()
    }

    /// The agent ended after the read of the list, while the rest was read.
    @Test func theStatusIsReadAgainRightBeforeTheAttach() async throws {
        let status = Page.StatusBox("ready")
        let page = try Page(box: status, git: { status.value.withLock { $0 = "idle" }; return Self.noRepository() })
        defer { page.daemon.stop() }
        let client = page.client(page.gate())
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        #expect(page.count("agent-session-attach") == 0 && page.reports == [.asleep])
        await client.close()
    }

    /// A read can take long. Its age counts from its start: a chat that comes after a long one reads for itself.
    @Test func aReadThatTookLongAnswersNoLaterChat() async throws {
        let page = try Page(status: "ready", listing: { Thread.sleep(forTimeInterval: 0.5) }, git: Self.noRepository)
        defer { page.daemon.stop() }
        let live = try LineTransport(path: page.daemon.path), reads = AgentSessionShowReads(), served = AgentSessionAttachServed()
        live.start(onEvent: { _, _, _ in }, onClose: { _ in })
        for chat in [Page.chat, Page.other] { _ = await reads.waits(chat, from: AgentSessionShowReader(transport: live, timeout: .seconds(5)), served) }
        #expect(page.count("chat.list") == 2)
        live.close()
    }

    /// The person clicks while the page's own try is judged: that try is refused, and the click stays for the next one.
    @Test func aTryJudgedBeforeTheClickDoesNotUseItUp() async throws {
        let click = Click()
        let page = try Page(status: "idle", listing: { click.press() }, git: Self.noRepository)
        defer { page.daemon.stop() }
        let gate = page.gate(), client = page.client(gate)
        click.gate.withLock { $0 = gate }
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        try await Self.attach(client)
        #expect(page.count("agent-session-attach") == 1)
        await client.close()
    }

    private final class Click: Sendable {
        let gate = Mutex<Rule?>(nil)
        func press() { gate.withLock { $0 }?.open() }
    }

    /// git never looks into a protected folder.
    @Test func aRunningChatInAProtectedFolderWaitsAndGitIsNotAsked() async throws {
        let page = try Page(status: "ready", folder: "/Users/sam/Documents/plan", git: Self.noRepository)
        defer { page.daemon.stop() }
        let client = page.client(page.gate())
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        #expect(page.count("agent-session-attach") == 0 && page.count("git.status") == 0 && page.reports == [.protectedFolder])
        await client.close()
    }

    @Test func aHomeFolderKeptInGitWaits() async throws {
        let page = try Page(status: "ready") { ["ok": true, "result": ["root": "/Users/sam"]] }
        defer { page.daemon.stop() }
        let client = page.client(page.gate())
        await #expect(throws: AgentSessionAttachError.self) { try await Self.attach(client) }
        #expect(page.count("agent-session-attach") == 0 && page.reports == [.protectedFolder])
        await client.close()
    }

    /// A machine this Mac runs itself, and this Mac: unchanged.
    @Test func aClientWithNoGateAttachesAsBefore() async throws {
        let page = try Page(status: "idle", capabilities: ["agent-session-visible-v1"], git: Self.noRepository)
        defer { page.daemon.stop() }
        let path = page.daemon.path
        let client = AgentSessionAttachClient(surface: 7) { DaemonEndpoint(socketPath: path) }
        try await Self.attach(client)
        try await client.typing(true)
        await client.close()
        let attach = try #require(page.daemon.frames.first { $0["cmd"] as? String == "agent-session-attach" })
        #expect(attach["visible"] == nil)
        #expect(page.count("mobile-chat-sessions") == 0 && page.count("agent-session-typing") == 1)
    }

    // MARK: Parked terminals

    /// Only the tree of this connection, with the terminal running in it, lets a view attach on another of the person's Macs.
    @Test @MainActor func aViewAttachesOnlyUnderALiveTreeThatShowsTheTerminal() throws {
        let store = DaemonStore()
        func fill(parked: Bool) {
            var tab = TabSnapshot(surface: 1, tabResourceID: "tab_a", terminalResourceID: "term_a", title: "a")
            if parked { (tab.dead, tab.relaunch) = (true, TabRelaunch(cwd: "/tmp", onShow: true)) }
            store.apply(snapshot: DaemonTree(generation: "boot-1", workspaces: [WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "w"), name: "w", screens: [
                ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [tab])])])]))
        }
        func refused(_ sought: ParkedTerminal.Sought, viewer: Bool = true) -> Bool {
            do { try ParkedTerminal.refuse(sought, in: store, viewer: viewer); return false } catch { return true }
        }
        let identity = DaemonIdentity(generation: "boot-1")
        fill(parked: false)
        #expect(!store.hasLiveTree && refused(.tab("tab_a")), "the tree saved at the last quit")
        _ = DaemonConnectionChange.connected(identity, nil).apply(to: store)
        #expect(!store.hasLiveTree && refused(.tab("tab_a")) && refused(.terminal("term_a")))
        #expect(!refused(.tab("tab_a"), viewer: false))
        fill(parked: false)
        #expect(store.hasLiveTree && !refused(.tab("tab_a")) && !refused(.terminal("term_a")))
        #expect(refused(.tab("tab_b")), "the tree has no such tab")
        #expect(!refused(.terminal("term_b")), "a terminal with no tab there: nothing waits to start")
        fill(parked: true)
        #expect(refused(.tab("tab_a")) && refused(.terminal("term_a")))
        _ = DaemonConnectionChange.disconnected("test").apply(to: store)
        #expect(!store.hasLiveTree)
    }

    @Test func aSavedScreenIsReadWithoutAStart() async throws {
        let daemon = try PresenceDaemon(capabilities: ["attach-no-start-v1"], answers: ["attach-surface": ["parked": true, "screen": "$ make\ndone"]])
        defer { daemon.stop() }
        let target = TerminalAttachment.Target(surface: 7, terminalResourceID: nil, generation: "boot-1")
        #expect(await ParkedTerminal.savedScreen(of: target, at: DaemonEndpoint(socketPath: daemon.path)) == "$ make\ndone")
        let attach = try #require(daemon.frames.first { $0["cmd"] as? String == "attach-surface" })
        #expect(attach["start"] as? Bool == false)
    }

    @Test func anOlderCmuxIsNotAskedForASavedScreen() async throws {
        let daemon = try PresenceDaemon(capabilities: [])
        defer { daemon.stop() }
        let target = TerminalAttachment.Target(surface: 7, terminalResourceID: nil, generation: "boot-1")
        #expect(await ParkedTerminal.savedScreen(of: target, at: DaemonEndpoint(socketPath: daemon.path)) == nil)
        #expect(!daemon.frames.contains { $0["cmd"] as? String == "attach-surface" })
    }
}
