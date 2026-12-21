import CmuxAgentQuestion
import CmuxMobileAgentChat
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileSurfaces
import Foundation
import Testing
@testable import CmuxMobileShell

/// The app's stores, as the Live Activity reads them: agent tabs at work or waiting, finished and
/// failed turns from the Feed, the Feed's asks under their push's event id, and Chief's task.
@Suite struct SurfaceSnapshotBuilderTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func workspace(_ id: String, mac: String = "mac-a", tabs: [WorkspaceTab]) -> Workspace {
        Workspace(id: id, macID: mac, title: "cmux", directory: "/w", tabs: tabs, lastActivityAt: now.addingTimeInterval(-20))
    }

    static func item(_ id: String, _ kind: FeedItem.Kind, tab: String = "t1", mac: String? = "mac-a", ago: TimeInterval = 60,
                     markdown: String = "**Done.** All tests pass\nmore") -> FeedItem {
        var item = FeedItem(id: id, kind: kind, workspaceID: "w1", tabID: tab, agentName: "Claude", harness: "claude",
                            workspaceTitle: "cmux", markdown: markdown, quote: nil, createdAt: now.addingTimeInterval(-ago))
        item.macID = mac
        return item
    }

    static func input(workspaces: [Workspace] = [], feed: [FeedItem] = [], chief: SurfaceSnapshotInput.ChiefTask? = nil,
                      previews: Bool = true, signedIn: Bool = true, offline: Bool = false) -> SurfaceSnapshotInput {
        SurfaceSnapshotInput(now: now, signedIn: signedIn, offline: offline, previews: previews,
                             macs: [MacDevice(id: "mac-a", name: "Studio", isOnline: true), MacDevice(id: "mac-a", name: "Studio", isOnline: true)],
                             workspaces: workspaces, feed: feed, chief: chief)
    }

    @Test func agentTabsAtWorkOrWaitingAreAgents() {
        let ws = Self.workspace("w1", tabs: [
            WorkspaceTab(id: "t1", kind: .agent, title: "Fix the login redirect", harness: "claude", agentStatus: .working),
            WorkspaceTab(id: "t2", kind: .terminal, title: "codex", harness: "codex", agentStatus: .waiting),
            WorkspaceTab(id: "t3", kind: .agent, title: "Idle", harness: "claude"),
            WorkspaceTab(id: "t4", kind: .terminal, title: "zsh"),
        ])
        var input = Self.input(workspaces: [ws])
        input.workingSince = [SurfaceAgent.id(mac: "mac-a", session: "t1"): Self.now.addingTimeInterval(-90)]
        let snapshot = SurfaceSnapshotBuilder.make(input)
        #expect(snapshot.connection == .live)
        #expect(snapshot.macs == [SurfaceMac(id: "mac-a", name: "Studio", online: true)])
        #expect(snapshot.agents.map(\.sessionID) == ["t1", "t2"])
        let claude = snapshot.agents[0]
        #expect(claude.name == "Claude" && claude.phase == .working && claude.workspace == "cmux")
        #expect(claude.detail == "Fix the login redirect")
        #expect(claude.startedAt == Self.now.addingTimeInterval(-90))
        #expect(snapshot.agents[1].name == "Codex" && snapshot.agents[1].phase == .needsYou)
    }

    @Test func aFinishedOrFailedTurnMakesAnIdleTabsAgentDone() {
        let ws = Self.workspace("w1", tabs: [WorkspaceTab(id: "t2", kind: .agent, title: "x", harness: "claude", agentStatus: .working)])
        let feed = [
            Self.item("turn-1", .response, tab: "t1", ago: 300),
            Self.item("turn-0", .failed, tab: "t1", ago: 900),
            Self.item("turn-2", .failed, tab: "t2", ago: 30),
            // Older than the plan's freshness, or another account's mock row: nothing.
            Self.item("turn-3", .response, tab: "t3", ago: ActivityPlan.freshness + 1),
            Self.item("turn-4", .response, tab: "t4", mac: nil),
        ]
        let snapshot = SurfaceSnapshotBuilder.make(Self.input(workspaces: [ws], feed: feed))
        #expect(snapshot.agents.map(\.sessionID) == ["t2", "t1"])
        let done = snapshot.agents[1]
        #expect(done.phase == .done)
        #expect(done.detail == "Done. All tests pass")
        #expect(done.updatedAt == Self.now.addingTimeInterval(-300))
        // t2 still works: its newer failure card does not override the tab.
        #expect(snapshot.agents[0].phase == .working)
    }

    @Test func askCardsAreAsksUnderTheirPushEventID() throws {
        let question = AgentQuestion(id: "q", source: .init(harness: .claude, session: "s"), items: [
            .init(id: "i", prompt: "Which branch?", options: [.init(id: "a", label: "main"), .init(id: "b", label: "dev")]),
        ])
        let permission = ACPPermissionRequest(id: "perm/1", toolCall: ACPToolCall(id: "c", title: "Run `bun test`", kind: .execute), options: [
            ACPPermissionOption(id: "o1", name: "Allow", kind: .allowOnce),
            ACPPermissionOption(id: "o2", name: "Always", kind: .allowAlways),
            ACPPermissionOption(id: "o3", name: "Deny", kind: .rejectOnce),
        ])
        var terminal = Self.item("term-mac-a-9", .needsInput, tab: "t5", markdown: "**Codex wants to run** `rm -rf build`")
        terminal.opensTerminal = true
        var answered = Self.item("ask-old", .permission(permission))
        answered.resolution = "Allowed"
        let feed = [
            Self.item("ask-perm/1", .permission(permission), tab: "t2", markdown: "**Permission:** Run `bun test`"),
            Self.item("ask-q 1", .question(question)),
            terminal,
            answered,
        ]
        let asks = SurfaceSnapshotBuilder.make(Self.input(feed: feed)).asks
        #expect(asks.map(\.eventID) == ["p-perm1", "p-q1", "term-mac-a-9"])
        #expect(asks[0].kind == .permission && asks[0].allowsAlways && asks[0].prompt == "Permission: Run `bun test`")
        #expect(asks[0].sessionID == "t2" && asks[0].macName == "Studio")
        #expect(asks[1].kind == .question && asks[1].options == ["main", "dev"] && asks[1].prompt == "Which branch?")
        // Answered in its terminal: no buttons.
        #expect(asks[2].kind == .question && asks[2].options.isEmpty)
    }

    /// The service keys activities and their tokens by the Mac's device id in lowercase.
    @Test func macsAreKeyedInLowercase() {
        let ws = Self.workspace("w1", mac: "MAC-B", tabs: [WorkspaceTab(id: "t1", kind: .agent, title: "x", harness: "claude", agentStatus: .working)])
        var input = Self.input(workspaces: [ws], feed: [Self.item("turn-1", .response, tab: "t2", mac: "MAC-B")])
        input.macs = [MacDevice(id: "MAC-B", name: "Air", isOnline: true)]
        let snapshot = SurfaceSnapshotBuilder.make(input)
        #expect(snapshot.macs.map(\.id) == ["mac-b"])
        #expect(Set(snapshot.agents.map(\.macID)) == ["mac-b"])
        #expect(ActivityPlan.make(from: snapshot, now: Self.now).entries.first?.attributes == MacActivityAttributes(macID: "mac-b", macName: "Air"))
        #if os(iOS)
        // A tap still routes with the store's spelling.
        #expect(AppSurfacePerformer.notificationRoute(.agent(macID: "mac-b", sessionID: "t1"), asks: [:], workspaces: [ws])
            == NotificationRoute(kind: "completed", mac: "MAC-B", workspaceID: "w1", tabID: "t1"))
        #endif
    }

    @Test func pushEventIDsMatchTheHosts() {
        // cmux-mobile-host notify.rs: `event_id("p", &["a b/c\u{0}d"]) == "p-abcd"`, at most 64.
        #expect(SurfaceSnapshotBuilder.pushEventID(prefix: "p", "a b/c\u{0}d") == "p-abcd")
        #expect(SurfaceSnapshotBuilder.pushEventID(prefix: "p", Substring(String(repeating: "x", count: 100))).count == 64)
    }

    @Test func chiefAtWorkIsAnAgentNamedChief() throws {
        let chief = SurfaceSnapshotInput.ChiefTask(macID: "mac-a", working: true, needsYou: false, step: "Triaging 4 new GitHub issues",
                                                   since: Self.now.addingTimeInterval(-40))
        let snapshot = SurfaceSnapshotBuilder.make(Self.input(chief: chief))
        let agent = try #require(snapshot.agents.first)
        #expect(agent.isChief && agent.name == "Chief" && agent.sessionID == SurfaceSnapshotBuilder.chiefSession)
        #expect(agent.phase == .working && agent.detail == "Triaging 4 new GitHub issues" && agent.startedAt == chief.since)
        let idle = SurfaceSnapshotInput.ChiefTask(macID: "mac-a", working: false, needsYou: false, step: nil, since: nil)
        #expect(SurfaceSnapshotBuilder.make(Self.input(chief: idle)).agents.isEmpty)
    }

    @Test func previewsOffAndConnectionCarryThrough() throws {
        let ws = Self.workspace("w1", tabs: [WorkspaceTab(id: "t1", kind: .agent, title: "Secret plan", harness: "claude", agentStatus: .working)])
        let snapshot = SurfaceSnapshotBuilder.make(Self.input(workspaces: [ws], previews: false, offline: true))
        #expect(!snapshot.previews && snapshot.connection == .offline)
        // The plan keeps the agent's text off the Lock Screen.
        let entry = try #require(ActivityPlan.make(from: snapshot, now: Self.now).entries.first)
        #expect(entry.state.detail == nil)
        #expect(SurfaceSnapshotBuilder.make(Self.input(workspaces: [ws], signedIn: false)).connection == .signedOut)
    }
}

#if os(iOS)
import UserNotifications

/// A Live Activity button answers only through the ask's delivered notification, read by the
/// same trust gate as its own buttons: trusted, it sends in the background (an Allow too: the
/// intent needs an unlocked phone); anything else opens the app.
@MainActor @Suite struct LiveActivityReplyTests {
    let permission = PushPayload(mac: "m", macName: "Studio", kind: .permission, eventId: "p-1", sessionId: "s", permissionId: "1",
                                 options: [PushOption(id: "o1", label: "Allow", kind: .allowOnce),
                                           PushOption(id: "o2", label: "Always", kind: .allowAlways),
                                           PushOption(id: "o3", label: "Deny", kind: .rejectOnce)])
    let question = PushPayload(mac: "m", kind: .question, eventId: "p-2", sessionId: "s", permissionId: "2",
                               questions: [PushQuestion(question: "Which?", options: [.init(label: "A"), .init(label: "B")])])

    func response(_ action: SurfaceAction, _ payload: PushPayload, gate: PushTrustGate = PushTrustGate(trust: nil, keys: nil),
                  now: Date = Date()) throws -> PushReplies.Response {
        let button = try #require(PushReplies.liveActivityButton(action))
        return PushReplies.Response(actionIdentifier: button.identifier, text: button.text, userInfo: payload.userInfo, fromPush: true,
                                    retries: nil, gate: gate, now: now)
    }

    @Test func aTrustedNotificationSendsInTheBackground() throws {
        guard case .send(let once) = PushReplies.liveActivityOutcome(try response(.allow(eventID: "p-1", always: false), permission)) else {
            Issue.record("not sent")
            return
        }
        #expect(once.action == .allow(optionID: "o1") && once.mac == "m" && once.eventId == "p-1" && once.permissionId == "1")
        guard case .send(let always) = PushReplies.liveActivityOutcome(try response(.allow(eventID: "p-1", always: true), permission)) else {
            Issue.record("not sent")
            return
        }
        #expect(always.action == .allow(optionID: "o2"))
        guard case .send(let deny) = PushReplies.liveActivityOutcome(try response(.deny(eventID: "p-1"), permission)) else {
            Issue.record("not sent")
            return
        }
        #expect(deny.action == .deny(optionID: "o3"))
        guard case .send(let option) = PushReplies.liveActivityOutcome(try response(.answer(eventID: "p-2", option: 1), question)) else {
            Issue.record("not sent")
            return
        }
        #expect(option.action == .option(1, label: "B") && option.eventId == "p-2")
    }

    @Test func anUntrustedOrStaleNotificationOnlyOpensTheApp() throws {
        // Another account's notification (the gate is not authorized): nothing to act on.
        let refused = PushTrustGate(trust: nil, keys: nil, authorized: false)
        #expect(PushReplies.liveActivityOutcome(try response(.allow(eventID: "p-1", always: false), permission, gate: refused)) == .open(nil))
        // Older than the gate's window: its buttons stop acting, a tap opens.
        var old = permission
        old.postedAt = Int(Date().timeIntervalSince1970 - PushTrustGate.maxAge - 60)
        #expect(PushReplies.liveActivityOutcome(try response(.allow(eventID: "p-1", always: false), old)) == .open(old))
        // An option the notification does not offer opens it.
        #expect(PushReplies.liveActivityOutcome(try response(.answer(eventID: "p-2", option: 5), question)) == .open(question))
    }

    @Test func buttonsMapToTheNotificationsOwn() {
        #expect(PushReplies.liveActivityButton(.allow(eventID: "e", always: false))?.identifier == "cmux.allow.once")
        #expect(PushReplies.liveActivityButton(.allow(eventID: "e", always: true))?.identifier == "cmux.allow.always")
        #expect(PushReplies.liveActivityButton(.deny(eventID: "e"))?.identifier == "cmux.deny")
        #expect(PushReplies.liveActivityButton(.answer(eventID: "e", option: 2))?.identifier == "cmux.option.2")
        #expect(PushReplies.liveActivityButton(.answer(eventID: "e", option: -1)) == nil)
        #expect(PushReplies.liveActivityButton(.reply(eventID: "e", text: "  ", dictated: false)) == nil)
        #expect(PushReplies.liveActivityButton(.reply(eventID: "e", text: " go ", dictated: false))?.text == "go")
        #expect(PushReplies.liveActivityButton(.open(.home)) == nil)
    }

    @Test func eventIDsAreReadFromPlainAndSealedPushes() {
        #expect(AppSurfacePerformer.eventID(of: permission.userInfo) == "p-1")
        let sealed: [AnyHashable: Any] = [PushTrustGate.sealedKey: ["v": 3, "mac": "m", "kind": "permission", "eventId": "p-9", "box": "b", "sig": "s"]]
        #expect(AppSurfacePerformer.eventID(of: sealed) == "p-9")
        #expect(AppSurfacePerformer.eventID(of: [:]) == nil)
    }

    @Test func tapsRouteLikeANotification() {
        let ws = Workspace(id: "w1", macID: "m", title: "cmux", directory: "/w",
                           tabs: [WorkspaceTab(id: "t1", kind: .agent, title: "x", harness: "claude")], lastActivityAt: Date())
        let ask = SurfaceAsk(eventID: "p-1", macID: "m", sessionID: "t1", kind: .permission, prompt: "", postedAt: Date())
        #expect(AppSurfacePerformer.notificationRoute(.ask(eventID: "p-1"), asks: ["p-1": ask], workspaces: [ws])
            == NotificationRoute(kind: "permission", mac: "m", workspaceID: "w1", tabID: "t1"))
        #expect(AppSurfacePerformer.notificationRoute(.ask(eventID: "gone"), asks: [:], workspaces: [ws]) == NotificationRoute(kind: "question"))
        #expect(AppSurfacePerformer.notificationRoute(.agent(macID: "m", sessionID: "t1"), asks: [:], workspaces: [ws])
            == NotificationRoute(kind: "completed", mac: "m", workspaceID: "w1", tabID: "t1"))
        #expect(AppSurfacePerformer.notificationRoute(.agent(macID: "m", sessionID: "chief"), asks: [:], workspaces: [])
            == NotificationRoute(kind: "chief", mac: "m"))
        #expect(AppSurfacePerformer.notificationRoute(.chief(threadID: "c"), asks: [:], workspaces: []) == NotificationRoute(kind: "chief", conversationID: "c"))
        #expect(AppSurfacePerformer.notificationRoute(.home, asks: [:], workspaces: []) == nil)
    }

    @Test func surfaceLinksOpen() {
        let route = SurfaceRoute.agent(macID: "m", sessionID: "t1")
        #expect(OpenedURL(url: route.url) == .surface(route))
        #if DEBUG
        #expect(OpenedURL(url: URL(string: "cmux-dev://live-activity?fixture=question")!) == .devLiveActivity("question"))
        #endif
    }
}
#endif
