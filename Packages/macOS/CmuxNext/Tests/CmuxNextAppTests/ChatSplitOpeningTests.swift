import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import Foundation
import Testing

/// Exercise the actual header dispatch with a store whose replies can lag behind its snapshots.
@MainActor
struct ChatSplitOpeningTests {
    private static let page = "http://localhost:5173/"

    @Test func previewFollowsOnlyTheConfirmedReplacementOfItsStandIn() {
        let row = HeaderSplitOrderTests.Row(), toggles = AgentChatSplitToggles()
        let pending = ProvisionalTab(), transaction = ClientTransactionID.generate()
        var opens = 0, closed: String?
        let store = row.store
        row.registry.register(Action(id: "openBrowser", title: "Preview", invoke: { _ in
            opens += 1
            if opens == 1 {
                store.intend(.createTab(pane: 1, provisional: pending.browser(url: Self.page, engine: "cef", profile: nil)),
                             transaction: transaction)
            }
        }, handler: {}))
        row.registry.register(Action(id: "closeTab", title: "Close", invoke: { closed = $0.target?.id }, handler: {}))
        row.click("preview", toggles: toggles, url: Self.page)
        #expect(toggles.headerState(chat: row.chat, store: store).lit == ["preview"])
        let made = TabSnapshot(surface: 7, tabResourceID: ResourceID(rawValue: "tab_preview"), kind: .browser,
                               url: Self.page, browserRenderer: "frontend", browserEngine: "cef")
        _ = store.apply(batch: [DaemonEventEnvelope(sequence: 1, event: .tabAdded(TabDelta(
            workspace: 1, screen: 1, pane: 1, surface: 7, index: 1, entity: made, clientTransactionID: nil)))])
        ProvisionalTab.created(transaction, surface: 7, in: store)
        store.noteSettled(transaction, at: 1)
        #expect(store.tab(id: pending.id) == nil)
        #expect(toggles.headerState(chat: row.chat, store: store).lit == ["preview"])
        row.click("preview", toggles: toggles, url: Self.page)
        #expect(closed == "tab_preview")
        #expect(opens == 1)
    }

    @Test func twoChatsObserveTheSecondReplyFirst() throws {
        for (button, action, kind) in [("preview", "openBrowser", TabKind.browser), ("splitDown", "splitDown", .remoteTerminal)] {
            let row = HeaderSplitOrderTests.Row(), requests = ChatSplitRequests()
            let a = AgentChatSplitToggles(requests: requests), b = AgentChatSplitToggles(requests: requests)
            row.userOpens(.other("agentChat"))
            let second = row.tabs[1], store = row.store
            var asks: [String: ChatSplitOpening] = [:]
            row.registry.register(Action(id: ActionID(rawValue: action), title: button, invoke: { invocation in
                if let chat = invocation.target?.id { asks[chat] = requests.current }
            }, handler: {}))
            let actions = AgentChatTabActions(tab: { second }, registry: { [registry = row.registry] in registry })
            row.click(button, toggles: a, url: Self.page)
            b.toggle(button, cwd: nil, url: Self.page, chat: second, store: store, actions: actions)
            let firstAsk = try #require(asks[row.chat]), secondAsk = try #require(asks[second])
            row.userOpens(kind)
            secondAsk.created(3, in: store)
            #expect(a.headerState(chat: row.chat, store: store).lit.isEmpty)
            #expect(b.headerState(chat: second, store: store).lit == [button])
            let wrongMachine = HeaderSplitOrderTests.Row()
            firstAsk.created(3, in: wrongMachine.store)
            #expect(a.headerState(chat: row.chat, store: store).lit.isEmpty)
            firstAsk.created(4, in: store) // A's reply precedes its record
            row.userOpens(kind)
            row.move(3, to: 1)
            firstAsk.created(3, in: store) // duplicate must not redirect A
            #expect(a.headerState(chat: row.chat, store: store).lit == [button])
            row.click(button, toggles: a, url: Self.page)
            #expect(row.tabs == [row.chat, second, "surface:3"])
            b.toggle(button, cwd: nil, url: Self.page, chat: second, store: store, actions: actions)
            #expect(row.tabs == [row.chat, second])
        }
    }

    @Test func unansweredOpenCannotAcquireALaterTab() {
        let row = HeaderSplitOrderTests.Row(), toggles = AgentChatSplitToggles()
        row.registry.register(Action(id: "openBrowser", title: "Preview", invoke: { _ in }, handler: {}))
        row.click("preview", toggles: toggles, url: Self.page)
        row.userOpens(.browser)
        #expect(toggles.headerState(chat: row.chat, store: row.store).lit.isEmpty)
        row.click("preview", toggles: toggles, url: Self.page)
        #expect(row.tabs == [row.chat, "surface:2"])
    }

    @Test func terminalContinuationKeepsItsOwnOpeningAndRunsTheOriginalCallback() throws {
        let row = HeaderSplitOrderTests.Row(), requests = ChatSplitRequests()
        let opening = ChatSplitOpening(id: "splitDown", chat: row.chat, store: row.store,
                                       tabs: try #require(row.store.tabs(inWorkspaceHolding: row.chat))) { $0.kind == .pty }
        var landed: [SurfaceID] = []
        let done = requests.withOpening(opening) {
            requests.recording(in: row.store) { landed.append($0) }
        }
        #expect(requests.current == nil)
        row.userOpens(.pty)
        row.userOpens(.pty)
        done?(3)
        let tabs = try #require(row.store.tabs(inWorkspaceHolding: row.chat))
        #expect(opening.tab(in: tabs, chat: row.chat, store: row.store)?.id == "surface:3")
        #expect(landed == [3])
    }

    @Test func pageRepliesAreOneShotAndScopedToTheChatAndStore() throws {
        let requests = ChatSplitRequests(), now = ContinuousClock.now
        let a = HeaderSplitOrderTests.Row(), b = HeaderSplitOrderTests.Row()
        let opening = ChatSplitOpening(id: "preview", chat: a.chat, store: a.store,
                                       tabs: try #require(a.store.tabs(inWorkspaceHolding: a.chat))) { $0.kind == .browser }
        var request: UUID?
        func take(_ row: HeaderSplitOrderTests.Row, chat: String, delay: Duration = .zero) -> ChatSplitOpening? {
            requests.take(request, chat: chat, store: row.store, browser: true, address: Self.page, now: now + delay)
        }
        func ask() {
            opening.run(in: requests) { request = requests.expect(chat: a.chat, store: a.store, browser: true, address: Self.page, now: now) }
        }
        ask()
        #expect(take(b, chat: a.chat) == nil)
        #expect(take(a, chat: "unrelated") == nil)
        #expect(requests.take(request, chat: a.chat, store: a.store, browser: true, address: nil, now: now) == nil)
        #expect(take(a, chat: a.chat) === opening)
        #expect(take(a, chat: a.chat) == nil)
        ask()
        #expect(take(a, chat: a.chat, delay: .seconds(21)) == nil)
    }

    @Test func refusedSplitDownNeverAdoptsThePagesOwnTerminal() {
        for delay in [1, 19, 21] {
            let row = HeaderSplitOrderTests.Row(), requests = ChatSplitRequests()
            let toggles = AgentChatSplitToggles(requests: requests), now = ContinuousClock.now
            let store = row.store, chat = row.chat
            row.registry.register(Action(id: "splitDown", title: "Down", invoke: { _ in
                _ = requests.expect(chat: chat, store: store, browser: false, address: nil, now: now)
            }, handler: {}))
            row.click("splitDown", toggles: toggles)
            // No reply from the page. Its own Terminal button later sends an untagged tab.open.
            let unrelated = requests.take(nil, chat: chat, store: store, browser: false, address: nil, now: now + .seconds(delay))
            row.userOpens(.pty)
            unrelated?.created(2, in: store)
            #expect(toggles.headerState(chat: chat, store: store).lit.isEmpty)
            row.click("splitDown", toggles: toggles)
            #expect(row.tabs == [chat, "surface:2"])
        }
    }

    @Test func sameChatOpensCanReturnAroundAnOrdinaryTerminalInEitherOrder() throws {
        for reversed in [false, true] {
            let row = HeaderSplitOrderTests.Row(), requests = ChatSplitRequests()
            let toggles = AgentChatSplitToggles(requests: requests)
            let store = row.store, chat = row.chat
            var ids: [UUID] = []
            row.registry.register(Action(id: "splitDown", title: "Down", invoke: { _ in
                if let id = requests.expect(chat: chat, store: store, browser: false, address: nil) { ids.append(id) }
            }, handler: {}))
            row.click("splitDown", toggles: toggles)
            row.click("splitDown", toggles: toggles)
            try #require(ids.count == 2)
            #expect(ids[0] != ids[1])
            func land(_ id: UUID?, surface: SurfaceID) {
                let header = requests.take(id, chat: chat, store: store, browser: false, address: nil)
                row.userOpens(.remoteTerminal)
                header?.created(surface, in: store)
            }
            land(nil, surface: 2)
            land(ids[reversed ? 1 : 0], surface: 3)
            land(ids[reversed ? 0 : 1], surface: 4)
            #expect(requests.take(ids[1], chat: chat, store: store, browser: false, address: nil) == nil)
            row.click("splitDown", toggles: toggles)
            #expect(row.tabs == [chat, "surface:2", reversed ? "surface:4" : "surface:3"])
        }
    }
}
