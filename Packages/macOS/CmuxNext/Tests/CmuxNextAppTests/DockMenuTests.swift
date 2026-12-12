import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextAgentPane
import Foundation
import Testing

/// The Dock icon's menu: which chats Continue, Unread and Recent list and in what order, and that
/// building the menu reads only cached values (no host call in the menu's own turn).
@MainActor @Suite
struct DockMenuTests {
    static func lane(_ id: String, title: String? = nil, updated: TimeInterval, unread: Bool = false,
                     hidden: Bool = false) -> AgentActivityLane {
        AgentActivityLane(id: id, name: "name-\(id)", title: title ?? "Chat \(id)", peer: nil, parent: nil, state: .idle,
                          since: Date(timeIntervalSince1970: updated), error: nil, unread: unread,
                          updatedAt: Date(timeIntervalSince1970: updated), sidebarRequiresOpen: hidden)
    }

    @Test func continueIsTheNewestChatAndRecentFollowsIt() {
        let lanes = (1...6).map { Self.lane("c\($0)", updated: TimeInterval($0)) }
        let chats = DockMenuChats.make(lanes: lanes, marks: .init(), now: Date(timeIntervalSince1970: 100))
        #expect(chats.last?.id == "c6")
        #expect(chats.recent.map(\.id) == ["c5", "c4", "c3"])
        #expect(chats.recentMore.map(\.id) == ["c2", "c1"])
        #expect(chats.unread.isEmpty && chats.unreadMore.isEmpty)
    }

    @Test func unreadLeavesReadArchivedSnoozedAndHiddenChatsOut() {
        let read = Self.lane("read", updated: 9, unread: true)
        let lanes = [Self.lane("u1", updated: 8, unread: true), Self.lane("u2", updated: 7, unread: true),
                     Self.lane("u3", updated: 6, unread: true), Self.lane("u4", updated: 5, unread: true),
                     read, Self.lane("gone", updated: 10, unread: true), Self.lane("nap", updated: 11, unread: true),
                     Self.lane("agent", updated: 12, unread: true, hidden: true), Self.lane("old", updated: 1)]
        var marks = AgentPriorityMarks.State()
        marks.read["read"] = AgentPriorityMarks.stamp(read)
        marks.archived = ["gone"]
        let nap = Self.lane("nap", updated: 11, unread: true)
        marks.snoozed["nap"] = .init(stamp: AgentPriorityMarks.stamp(nap), until: Date(timeIntervalSince1970: 1000))
        let chats = DockMenuChats.make(lanes: lanes, marks: marks, now: Date(timeIntervalSince1970: 100))
        #expect(chats.last?.id == "read")
        #expect(chats.unread.map(\.id) == ["u1", "u2", "u3"])
        #expect(chats.unreadMore.map(\.id) == ["u4"])
        // Recent leaves out Continue's chat and the unread ones already shown.
        #expect(chats.recent.map(\.id) == ["u4", "old"])
    }

    @Test func titlesFitOnOneShortLine() {
        #expect(DockMenuChats.title("  Fix\nthe   dock\tmenu ") == "Fix the dock menu")
        let long = DockMenuChats.title(String(repeating: "a", count: 80), limit: 10)
        #expect(long == "aaaaaaaaa…" && long.count == 10)
        let empty = DockMenuChats.make(lanes: [Self.lane("x", title: "", updated: 1)], marks: .init())
        #expect(empty.last?.title == "name-x")
    }

    @Test func choicesListUsableHarnessesAndMachinesOnlyWhenThereIsMoreThanThisMac() {
        let rows = [AcpmuxHarnessRow(id: "codex", kind: "acp", source: "path"),
                    AcpmuxHarnessRow(id: "broken", kind: "acp", source: "path", problem: "not signed in"),
                    AcpmuxHarnessRow(id: "claude", name: "Claude", kind: "claude-stdio", source: "path")]
        let local = AgentChatDestinations.local(title: "This Mac")
        let alone = DockMenuChoices.make(harnesses: rows, machines: [local])
        #expect(alone.harnesses.map(\.title) == ["Claude", "Codex"])
        #expect(alone.machines.isEmpty)
    }

    @MainActor final class Host: DockMenuHost {
        var reads = 0
        var newChats: [[String: ActionValue]] = []
        var opened: [String] = []
        func dockMenuHarnesses() async -> [AcpmuxHarnessRow] { reads += 1; return [AcpmuxHarnessRow(id: "codex", kind: "acp", source: "path")] }
        func dockMenuMachines() async -> [AgentChatDestinations.Destination] { [] }
        var dockMenuHasWindow = true
        var dockMenuHasPane = true
        var dockMenuWindow: DockMenuWindow { !dockMenuHasWindow ? .closed : dockMenuHasPane ? .pane : .noPane }
        var reopens = 0
        /// What the reopen does in its own call (a closed window brought back mounts its panes there).
        var onReopen: (() -> Void)?
        func dockMenuReopenWindow() { reopens += 1; onReopen?() }
        func dockMenuNewChat(_ arguments: [String: ActionValue]) { newChats.append(arguments) }
        /// Chats a tab already shows: they open with no pane, as a session link reveals its tab.
        var shownChats: Set<String> = []
        struct NoPane: Error {}
        func dockMenuOpenChat(_ id: String) throws {
            guard dockMenuWindow == .pane || (dockMenuWindow != .closed && shownChats.contains(id)) else { throw NoPane() }
            opened.append(id)
        }
        func dockMenuRefuse(_ reason: String) {}
    }

    /// The rows the one-pass build keeps are the ones a filter and sort of every lane listed (the build before
    /// hq#43384), over random lanes, ties, read, archived, snoozed and hidden chats.
    @Test func theOnePassBuildListsWhatASortOfEveryLaneListed() {
        var random = SystemRandomNumberGenerator()
        for round in 0..<200 {
            let count = Int.random(in: 0...60, using: &random)
            let lanes = (0..<count).map { index in
                Self.lane("r\(round)-\(index)", updated: TimeInterval(Int.random(in: 0...20, using: &random)),
                          unread: Bool.random(using: &random), hidden: Int.random(in: 0..<8, using: &random) == 0)
            }
            var marks = AgentPriorityMarks.State()
            for lane in lanes where Int.random(in: 0..<6, using: &random) == 0 { marks.read[lane.id] = AgentPriorityMarks.stamp(lane) }
            for lane in lanes where Int.random(in: 0..<8, using: &random) == 0 { marks.archived.insert(lane.id) }
            for lane in lanes where Int.random(in: 0..<8, using: &random) == 0 {
                marks.snoozed[lane.id] = .init(stamp: AgentPriorityMarks.stamp(lane), until: Date(timeIntervalSince1970: 1000))
            }
            let (shown, more) = (Int.random(in: 0...4, using: &random), Int.random(in: 0...6, using: &random))
            let now = Date(timeIntervalSince1970: 100)
            #expect(DockMenuChats.make(lanes: lanes.shuffled(using: &random), marks: marks, now: now, shown: shown, more: more)
                == Self.sortedBuild(lanes, marks: marks, now: now, shown: shown, more: more))
        }
    }

    /// The build before hq#43384: every lane filtered and sorted.
    static func sortedBuild(_ lanes: [AgentActivityLane], marks: AgentPriorityMarks.State, now: Date, shown: Int, more: Int) -> DockMenuChats {
        let listed = lanes.filter { lane in
            guard !lane.sidebarRequiresOpen, !marks.archived.contains(lane.id) else { return false }
            return !marks.isSnoozed(lane.id, stamp: AgentPriorityMarks.stamp(lane), now: now)
        }.sorted(by: DockMenuChats.newerFirst)
        guard let first = listed.first else { return .empty }
        let chat = { (lane: AgentActivityLane) in DockMenuChats.Chat(id: lane.id, title: DockMenuChats.title(lane.title.isEmpty ? lane.name : lane.title)) }
        let unreadLanes = listed.filter { $0.unread && marks.read[$0.id] != AgentPriorityMarks.stamp($0) }
        let unread = unreadLanes.prefix(shown).map(chat)
        let shownUnread = Set(unread.map(\.id))
        let recentLanes = listed.dropFirst().filter { !shownUnread.contains($0.id) }
        return DockMenuChats(last: chat(first), unread: Array(unread), unreadMore: unreadLanes.dropFirst(shown).prefix(more).map(chat),
                             recent: recentLanes.prefix(shown).map(chat), recentMore: recentLanes.dropFirst(shown).prefix(more).map(chat))
    }

    /// The store's probe: a write copies the map only while a reader keeps it.
    @Test func aLaneStoreCountsTheWritesThatCopyTheMapForAReaderThatKeptIt() {
        let store = AgentLaneStore()
        store.lanes = ["a": Self.lane("a", updated: 1), "b": Self.lane("b", updated: 1)]
        store.set("a", Self.lane("a", updated: 2))
        #expect(store.sharedCopies == 0)
        let kept = store.lanes
        store.set("a", Self.lane("a", updated: 3))
        #expect(store.sharedCopies == 1)
        #expect(kept["a"]?.updatedAt == Date(timeIntervalSince1970: 2))
        store.set("a", Self.lane("a", updated: 4))
        #expect(store.sharedCopies == 1)
    }

    /// hq#43384 (hang-watch 6d9d678297): the Dock menu handed a copy of the whole lane map to a detached build, so
    /// while that build ran, the feed's next `AgentLaneStore.set` copied every lane on the main thread (2.1 and 2.2 s
    /// on Leo's Mac, waiting on page faults). Agents stream steps while the Dock rebuilds: no write may copy the map.
    @Test func theDockMenuNeverKeepsTheLanesMapSoAgentStepsWriteInPlace() async throws {
        let count = 20_000
        let store = AgentLaneStore()
        store.lanes = Dictionary(uniqueKeysWithValues: (0..<count).map { ("s\($0)", Self.lane("s\($0)", updated: TimeInterval($0))) })
        let clock = ContinuousClock()
        // What one shared write costs at this size: the copy the hang sampled.
        let kept = store.lanes
        var started = clock.now
        store.set("s0", Self.lane("s0", updated: 0.5))
        let sharedWrite = clock.now - started
        #expect(kept.count == count)
        let probeCopies = store.sharedCopies
        // What the Dock's build costs on the main thread now, at this size.
        started = clock.now
        _ = DockMenuChats.make(lanes: store.lanes.values, marks: .init())
        let build = clock.now - started

        let controller = DockMenuController(lanes: store, marks: AgentPriorityMarks(defaults: nil), host: Host(), throttle: .zero)
        controller.start()
        var inWrites = Duration.zero, slowest = Duration.zero
        let writes = 200
        var lastID = ""
        for step in 0..<writes {
            lastID = "s\((step * 97) % count)"
            started = clock.now
            store.set(lastID, Self.lane(lastID, updated: TimeInterval(count + step)))
            let took = clock.now - started
            inWrites += took
            slowest = max(slowest, took)
            try await Task.sleep(for: .milliseconds(2))
        }
        let deadline = clock.now + .seconds(20)
        while controller.chats.last?.id != lastID, clock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        controller.stop()
        let copies = store.sharedCopies - probeCopies
        print("dock-lane-copy: lanes=\(count) writes=\(writes) sharedCopies=\(copies) writesTotal=\(inWrites) slowestWrite=\(slowest) "
            + "oneSharedWrite=\(sharedWrite) dockBuildOnMain=\(build)")
        #expect(probeCopies == 1)
        #expect(controller.chats.last?.id == lastID)
        #expect(copies == 0)
    }

    @Test func theMenuIsBuiltFromCachedRowsWithoutCallingTheHost() {
        let host = Host()
        let controller = DockMenuController(lanes: AgentLaneStore(), marks: AgentPriorityMarks(defaults: nil), host: host)
        let menu = controller.menu()
        // The read for the next open is started, not awaited: nothing ran in the menu's turn.
        #expect(host.reads == 0)
        #expect(menu.items.map(\.title) == [DockMenuStrings.newChat])
        controller.stop()
    }

    @Test func rowsRunInOrderWithSectionHeadersAndForwardTheirAction() throws {
        let chats = DockMenuChats(last: .init(id: "a", title: "Alpha"), unread: [.init(id: "b", title: "Beta")],
                                  recent: [.init(id: "c", title: "Gamma")], recentMore: [.init(id: "d", title: "Delta")])
        let choices = DockMenuChoices(harnesses: [.init(id: "codex", title: "Codex")], machines: [.init(id: "local", title: "This Mac"), .init(id: "peer:m", title: "m")])
        let menu = DockMenuBuilder.menu(chats: chats, choices: choices, target: nil, action: NSSelectorFromString("pick:"))
        #expect(menu.items.map(\.title) == [DockMenuStrings.newChat, DockMenuStrings.newChatIn, DockMenuStrings.continueChat("Alpha"),
                                            "", DockMenuStrings.unread, "Beta", "", DockMenuStrings.recent, "Gamma", DockMenuStrings.more])
        #expect(menu.items[4].isEnabled == false && menu.items[7].isEnabled == false)
        let newIn = try #require(menu.items[1].submenu)
        #expect(newIn.items.map(\.title) == ["Codex", "", "This Mac", "m"])
        let box = try #require(newIn.items[3].representedObject as? DockMenuBuilder.Box)
        #expect(box.action == .newChat(harness: nil, machine: "peer:m"))
        let more = try #require(menu.items[9].submenu)
        #expect((more.items[0].representedObject as? DockMenuBuilder.Box)?.action == .open(chat: "d"))
    }

    /// #33238: with no window open, a row opens one and runs once its first pane mounts, keeping
    /// New Chat in ▸'s harness or machine; before, the choice was dropped and chat rows ran with
    /// no pane to open in.
    @Test func aRowPickedWithNoWindowRunsOnceTheWindowsFirstPaneMounts() {
        let host = Host()
        host.dockMenuHasWindow = false
        let controller = DockMenuController(lanes: AgentLaneStore(), marks: AgentPriorityMarks(defaults: nil), host: host)
        controller.run(.newChat(harness: "codex", machine: nil))
        #expect(host.reopens == 1)
        #expect(host.newChats.isEmpty)
        #expect(controller.waiting == .newChat(harness: "codex", machine: nil))
        // A later pick replaces the waiting one.
        controller.run(.newChat(harness: nil, machine: "peer:m"))
        host.dockMenuHasWindow = true
        controller.windowDidShowContent()
        #expect(host.newChats == [["host": .string("peer:m")]])
        #expect(!controller.isWaiting)
        controller.windowDidShowContent() // runs once
        #expect(host.newChats.count == 1)

        host.dockMenuHasWindow = false
        controller.run(.open(chat: "a"))
        #expect(host.opened.isEmpty)
        host.dockMenuHasWindow = true
        controller.windowDidShowContent()
        #expect(host.opened == ["a"])
        controller.stop()
    }

    @Test func plainNewChatWithNoWindowUsesTheNewWindowsNewTabPage() {
        let host = Host()
        host.dockMenuHasWindow = false
        let controller = DockMenuController(lanes: AgentLaneStore(), marks: AgentPriorityMarks(defaults: nil), host: host)
        controller.run(.newChat(harness: nil, machine: nil))
        controller.windowDidShowContent()
        #expect(host.reopens == 1 && !controller.isWaiting && host.newChats.isEmpty)
        controller.stop()
    }

    @Test func aWaitingRowWaitsForAPaneInTheActiveWindow() {
        let host = Host()
        host.dockMenuHasWindow = false
        host.dockMenuHasPane = false
        let controller = DockMenuController(lanes: AgentLaneStore(), marks: AgentPriorityMarks(defaults: nil), host: host)
        controller.run(.open(chat: "a"))
        host.dockMenuHasWindow = true
        controller.windowDidShowContent() // a window, but its active window shows no pane yet
        #expect(host.opened.isEmpty && controller.isWaiting)
        host.dockMenuHasPane = true
        controller.windowDidShowContent()
        #expect(host.opened == ["a"] && !controller.isWaiting)
        controller.stop()
    }

    @Test func aPickWithAWindowOpenDropsAStaleWaitingPick() {
        let host = Host()
        host.dockMenuHasWindow = false
        let controller = DockMenuController(lanes: AgentLaneStore(), marks: AgentPriorityMarks(defaults: nil), host: host)
        controller.run(.open(chat: "stale"))
        host.dockMenuHasWindow = true
        controller.run(.open(chat: "b"))
        #expect(!controller.isWaiting)
        controller.windowDidShowContent() // a later first-pane mount runs nothing old
        #expect(host.opened == ["b"])
        controller.stop()
    }

    /// A closed window brought back mounts its panes inside the reopen call: the first-pane hook
    /// must already see the pick waiting, and the pick runs.
    @Test func aReopenThatMountsAtOnceStillRunsThePick() {
        let host = Host()
        host.dockMenuHasWindow = false
        host.dockMenuHasPane = false
        let controller = DockMenuController(lanes: AgentLaneStore(), marks: AgentPriorityMarks(defaults: nil), host: host)
        var hookSawWaiting = false
        host.onReopen = {
            host.dockMenuHasWindow = true
            host.dockMenuHasPane = true
            hookSawWaiting = controller.isWaiting // WorkspaceContentController's first mount
        }
        controller.run(.open(chat: "a"))
        #expect(hookSawWaiting)
        if hookSawWaiting { controller.windowDidShowContent() } // the hook's deferred call
        #expect(host.opened == ["a"])
        controller.stop()
    }

    /// The last window closed on a top page (History): it comes back with no pane mounted. A chat a
    /// tab already shows is revealed at once, as before, instead of waiting for a pane.
    @Test func aReopenedTopPageWindowRevealsAChatATabShows() {
        let host = Host()
        host.dockMenuHasWindow = false
        host.dockMenuHasPane = false
        host.shownChats = ["a"]
        let controller = DockMenuController(lanes: AgentLaneStore(), marks: AgentPriorityMarks(defaults: nil), host: host)
        host.onReopen = { host.dockMenuHasWindow = true }
        controller.run(.open(chat: "a"))
        #expect(host.opened == ["a"] && !controller.isWaiting)
        controller.stop()
    }

    @Test func aPlainNewChatDropsAWaitingPick() {
        let host = Host()
        host.dockMenuHasWindow = false
        host.dockMenuHasPane = false
        let controller = DockMenuController(lanes: AgentLaneStore(), marks: AgentPriorityMarks(defaults: nil), host: host)
        controller.run(.open(chat: "a"))
        controller.run(.newChat(harness: nil, machine: nil))
        #expect(!controller.isWaiting)
        controller.stop()
    }

    /// #33727: a terminal harness opens a terminal, not a chat, so New Chat in ▸ leaves it out.
    @Test func newChatInLeavesTerminalHarnessesOut() {
        let rows = [AcpmuxHarnessRow(id: "codex", kind: "acp", source: "path"),
                    AcpmuxHarnessRow(id: "shell", kind: "terminal", source: "user-file"),
                    AcpmuxHarnessRow(id: "claude", name: "Claude", kind: "claude-stdio", source: "path")]
        let choices = DockMenuChoices.make(harnesses: rows, machines: [AgentChatDestinations.local(title: "This Mac")])
        #expect(choices.harnesses.map(\.id) == ["claude", "codex"])
    }
}
