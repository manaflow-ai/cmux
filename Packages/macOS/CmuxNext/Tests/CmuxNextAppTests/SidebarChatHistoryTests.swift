import AppKit
import CmuxNextActions
@testable import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextAgentPane
@testable import CmuxNextDesign
import CmuxNextSettings
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// With `sidebar.sessionTree` on, chats stay in the sidebar after their workspace closes: a Pinned
/// block above the workspaces and a calm Earlier block under them, rendered natively in AppKit.
@MainActor @Suite(.serialized) struct SidebarChatHistoryTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// `count` chats, newest first (`c0` newest).
    private static func chats(_ count: Int) -> [SidebarHistoryChat] {
        (0..<count).map {
            SidebarHistoryChat(id: "c\($0)", title: "chat \($0)", updatedAt: start.addingTimeInterval(-Double($0) * 60),
                               harness: $0.isMultiple(of: 2) ? "codex" : "claude-code")
        }
    }

    private static func make(_ index: [SidebarHistoryChat], live: Set<String> = [], pinned: [String] = [], limit: Int = 3,
                             folded: Bool = false) -> SidebarChatHistoryState {
        let byID = Dictionary(uniqueKeysWithValues: index.map { ($0.id, $0) })
        let skipped = live.union(pinned)
        let more = index.filter { !skipped.contains($0.id) }.count > limit
        return SidebarChatHistoryState.make(newest: index, chat: { byID[$0] }, live: live, pinned: pinned, limit: limit, folded: folded,
                                            more: more)
    }

    // MARK: State

    @Test func earlierListsOnePageOfTheChatsNoWorkspaceShowsAndPinsInPinOrder() {
        let state = Self.make(Self.chats(10), live: ["c0", "c2"], pinned: ["c5", "c1", "gone"])
        #expect(state.pinned.map(\.id) == ["c5", "c1"])
        #expect(state.earlier.map(\.id) == ["c3", "c4", "c6"])
        #expect(state.hasEarlier)
        #expect(state.hasMore)
    }

    @Test func theLastPageHasNoShowMoreAndAnEmptyIndexNoEarlier() {
        let last = Self.make(Self.chats(4), live: ["c0"], limit: 3)
        #expect(last.earlier.map(\.id) == ["c1", "c2", "c3"])
        #expect(!last.hasMore)
        let none = Self.make([], pinned: ["c1"])
        #expect(!none.hasEarlier && none.pinned.isEmpty)
        #expect(Self.make(Self.chats(2), live: ["c0", "c1"]).hasEarlier == false)
    }

    @Test func foldedEarlierKeepsItsHeaderButListsNoRows() {
        let state = Self.make(Self.chats(10), folded: true)
        #expect(state.hasEarlier)
        #expect(state.earlier.isEmpty)
        #expect(!state.hasMore)
        #expect(state.earlierHeight(.standard) == SidebarLayoutMetrics.standard.sectionHeaderHeight)
    }

    @Test func aPageReadsOnlyThePage() {
        var read = 0
        let index = Self.chats(5_000)
        let lazy = index.lazy.map { chat -> SidebarHistoryChat in
            read += 1
            return chat
        }
        let state = SidebarChatHistoryState.make(newest: lazy, chat: { _ in nil }, live: ["c1"], pinned: [],
                                                 limit: SidebarChatHistory.pageSize, folded: false, more: true)
        #expect(state.earlier.count == SidebarChatHistory.pageSize)
        #expect(state.hasMore)
        #expect(read == SidebarChatHistory.pageSize + 1)
    }

    @Test func heightsAreAHeaderAndOneRowPerChatPlusShowMore() {
        let m = SidebarLayoutMetrics.standard
        let row = m.rowHeight + m.rowSpacing
        let state = Self.make(Self.chats(10), pinned: ["c9"])
        #expect(state.pinnedHeight(m) == m.sectionHeaderHeight + row)
        #expect(state.earlierHeight(m) == m.sectionHeaderHeight + 4 * row)
        #expect(SidebarChatHistoryState().pinnedHeight(m) == 0)
        #expect(SidebarChatHistoryState().earlierHeight(m) == 0)
    }

    // MARK: Layout

    private static let workspaces = [
        SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [
            .workspace(SidebarWorkspace(id: WorkspaceID("a"), title: "a")),
            .workspace(SidebarWorkspace(id: WorkspaceID("b"), title: "b"))
        ])
    ]

    private static func layout(_ history: SidebarChatHistoryState?, filter: Set<WorkspaceID>? = nil) -> SidebarLayout {
        var options = SidebarLayoutOptions()
        options.sessionTree = SidebarSessionTreeState()
        options.chatHistory = history
        options.filterMatches = filter
        return SidebarLayout.make(sections: workspaces, metrics: .standard, options: options)
    }

    @Test func pinnedSitsAboveTheWorkspacesAndEarlierUnderThemInGapsNoRowHitTests() throws {
        let m = SidebarLayoutMetrics.standard
        let history = Self.make(Self.chats(10), pinned: ["c9"])
        let layout = Self.layout(history)
        let pinnedY = try #require(layout.pinnedChatsY)
        let earlierY = try #require(layout.earlierChatsY)
        let first = try #require(layout.rows.first { if case .workspace = $0.key { true } else { false } })
        let last = try #require(layout.rows.last { if case .workspace = $0.key { true } else { false } })
        #expect(pinnedY + history.pinnedHeight(m) <= first.y)
        #expect(earlierY >= last.maxY)
        #expect(layout.totalHeight >= earlierY + history.earlierHeight(m))
        for y in [pinnedY + 1, earlierY + 1, earlierY + history.earlierHeight(m) - 1] {
            #expect(layout.row(at: y) == nil)
        }
    }

    @Test func withoutHistoryOrWhileFilteringTheListDrawsAsBefore() {
        let plain = Self.layout(nil)
        #expect(plain.pinnedChatsY == nil && plain.earlierChatsY == nil)
        #expect(Self.layout(SidebarChatHistoryState()).totalHeight == plain.totalHeight)
        let filtered = Self.layout(Self.make(Self.chats(10), pinned: ["c1"]), filter: [WorkspaceID("a")])
        #expect(filtered.pinnedChatsY == nil && filtered.earlierChatsY == nil)
    }

    @Test func layoutEqualityIncludesChatHistoryPlacement() {
        var before = Self.layout(nil)
        var after = before
        after.pinnedChatsY = 12
        after.earlierChatsY = 96
        #expect(before != after)
        before.pinnedChatsY = after.pinnedChatsY
        before.earlierChatsY = after.earlierChatsY
        #expect(before == after)
    }

    @Test func pinnedStillShowsWhenNoComputerListsARow() {
        var options = SidebarLayoutOptions()
        options.chatHistory = Self.make([], pinned: [])
        let empty: [SidebarSection] = []
        #expect(SidebarLayout.make(sections: empty, metrics: .standard, options: options).pinnedChatsY == nil)
        options.chatHistory = SidebarChatHistoryState(pinned: Self.chats(1))
        #expect(SidebarLayout.make(sections: empty, metrics: .standard, options: options).pinnedChatsY != nil)
    }

    // MARK: Pins, the fold and pages

    private static func defaults() throws -> UserDefaults {
        let suite = "SidebarChatHistoryTests.\(UUID().uuidString)"
        return try #require(UserDefaults(testSuiteName: suite))
    }

    @Test func pinsAndTheFoldAreKeptAcrossLaunchesAndPagesAreNot() throws {
        let defaults = try Self.defaults()
        let history = SidebarChatHistory(defaults: defaults)
        history.setPinned("b", true)
        history.setPinned("a", true)
        history.setPinned("b", true)
        history.toggleEarlier()
        history.showMore()
        #expect(history.limit == 2 * SidebarChatHistory.pageSize)
        let relaunched = SidebarChatHistory(defaults: defaults)
        #expect(relaunched.pinned == ["b", "a"])
        #expect(relaunched.earlierFolded)
        #expect(relaunched.limit == SidebarChatHistory.pageSize)
        relaunched.setPinned("b", false)
        #expect(SidebarChatHistory(defaults: defaults).pinned == ["a"])
    }

    // MARK: Native AppKit rows

    private static func host(_ part: SidebarChatHistoryHost.Part, history: SidebarChatHistory) -> SidebarChatHistoryHost {
        let host = SidebarChatHistoryHost(part: part)
        host.history = history
        return host
    }

    @Test func earlierRendersThePageOnlyAndItsNativeRowsOpenFoldShowMoreAndPin() throws {
        let history = SidebarChatHistory(defaults: try Self.defaults())
        var opened: [String] = []
        history.onOpen = { opened.append($0) }
        let host = Self.host(.earlier, history: history)
        host.show(Self.make(Self.chats(50), limit: 3), metrics: .standard, width: 240)
        let block = try #require(host.block)
        #expect(block.rows.map(\.title) == ["chat 0", "chat 1", "chat 2"])
        #expect(block.tail == .more)
        #expect(!block.folded)
        #expect(block.height == Self.make(Self.chats(50), limit: 3).earlierHeight(.standard))
        #expect(host.realizedRows.count == 3)

        // Pressing row 1 opens c1 (and VoiceOver AXPress works directly on the native view).
        #expect(host.realizedRows[1]?.accessibilityPerformPress() == true)
        #expect(opened == ["c1"])

        // Opening an unknown chat outside the block is ignored.
        host.open("c49")
        #expect(opened == ["c1"])

        // Context menu uses the registry's Pin / Unpin action retitled for this chat.
        let registry = ActionRegistry(catalog: ActionCatalog.all, aliases: ActionCatalog.legacyAliases)
        SidebarChatHistoryFeed.bind(into: registry, history: history)
        let menu = try #require(host.contextMenu(for: "c1"))
        #expect(menu.items.map(\.title) == [Strings.chatHistoryPin])
        let run = try #require(menu.items.first.flatMap(ActionRegistry.menuRun(of:)))
        #expect(run.id == SidebarChatHistoryFeed.togglePinAction)
        #expect(run.target == ActionTargetRef(kind: .sidebarItem, id: "c1"))
        #expect(registry.perform(run.id, invocation: ActionInvocation(target: run.target)))
        #expect(history.pinned == ["c1"])
        #expect(host.contextMenu(for: "c1")?.items.map(\.title) == [Strings.chatHistoryUnpin])

        #expect(host.tailView.accessibilityPerformPress() == true)
        #expect(history.limit == 2 * SidebarChatHistory.pageSize)
        #expect(host.headerView.accessibilityPerformPress() == true)
        #expect(history.earlierFolded)
    }

    @Test func aBlockUpdatesOnlyWhenItChanges() throws {
        let host = Self.host(.earlier, history: SidebarChatHistory(defaults: try Self.defaults()))
        let state = Self.make(Self.chats(5), limit: 3)
        host.show(state, metrics: .standard, width: 240)
        host.show(state, metrics: .standard, width: 240)
        #expect(host.revision == 1)
        host.show(Self.make(Self.chats(5), limit: 4), metrics: .standard, width: 240)
        #expect(host.revision == 2)
    }

    @Test func foldedEarlierRendersNoRowsAndNoShowMore() throws {
        let host = Self.host(.earlier, history: SidebarChatHistory(defaults: try Self.defaults()))
        host.show(Self.make(Self.chats(5), limit: 3, folded: true), metrics: .standard, width: 240)
        let block = try #require(host.block)
        #expect(block.rows.isEmpty)
        #expect(block.tail == nil)
        #expect(block.folded)
        #expect(host.realizedRows.isEmpty)
        #expect(host.tailView.isHidden)
        #expect(block.height == SidebarLayoutMetrics.standard.sectionHeaderHeight)
    }

    @Test func pinnedDoesNotFoldAndHasNoTail() throws {
        let history = SidebarChatHistory(defaults: try Self.defaults())
        let host = Self.host(.pinned, history: history)
        host.show(SidebarChatHistoryState(pinned: Self.chats(2)), metrics: .standard, width: 240)
        let block = try #require(host.block)
        #expect(block.rows.map(\.title) == ["chat 0", "chat 1"])
        #expect(block.tail == nil)
        #expect(!block.folded)
        #expect(block.part == .pinned)
        #expect(host.headerView.accessibilityPerformPress() == false)
        #expect(!history.earlierFolded)
    }

    // MARK: The feed

    @Test func aLaneNamesTheIndexedChatItsSessionContinues() {
        func lane(_ family: String?, _ agentSession: String?) -> AgentActivityLane? {
            var summary: [String: Any] = ["sessionId": "s1", "lane": ["state": "idle"]]
            summary["family"] = family
            summary["agentSessionId"] = agentSession
            return AgentActivityLane.of(summary: summary)
        }
        #expect(lane("claude", "abc")?.chat == "claude-code:abc")
        #expect(lane("codex", "xyz")?.chat == "codex:xyz")
        #expect(lane("gemini", "abc")?.chat == nil)
        #expect(lane("claude", nil)?.chat == nil)
    }

    @Test func theFeedListsTheWindowAndNamesUntitledOnes() {
        let json: [[String: Any]] = [
            ["key": "claude-code:1", "sessionId": "1", "harness": "claude-code", "title": "Fix the build", "updatedMs": 3_000],
            ["key": "codex:2", "sessionId": "2", "harness": "codex", "cwd": "/Users/me/cmux", "updatedMs": 2_000],
            ["key": "claude-code:4", "sessionId": "4", "harness": "claude-code", "updatedMs": 500]
        ]
        let rows = json.compactMap(AcpmuxChat.init(json:))
        let inputs = SidebarChatHistoryFeed.Inputs(live: ["claude-code:1"], pinned: [], limit: 10, folded: false)
        #expect(inputs.earlierSpec.topLevel)
        #expect(inputs.earlierSpec.exclude == ["claude-code:1"])
        let state = SidebarChatHistoryFeed.state(earlier: rows, more: false, pinned: [], inputs: inputs)
        #expect(state.earlier.map(\.id) == ["codex:2", "claude-code:4"])
        #expect(state.earlier.map(\.title) == ["cmux", "claude-code"])
        #expect(state.earlier.map(\.harness) == ["codex", "claude-code"])
    }

    @Test func showMoreIsAcpmuxsHasMore() throws {
        let inputs = SidebarChatHistoryFeed.Inputs(live: [], pinned: [], limit: 2, folded: false)
        #expect(inputs.earlierSpec.limit == 2)
        #expect(SidebarChatHistoryFeed.Inputs(live: [], pinned: [], limit: 2, folded: true).earlierSpec.limit == 1)
        let windows = AcpmuxChatWindows()
        var sent: [[String: any Sendable]] = []
        windows.connected { (_: String, params: [String: any Sendable]) in sent.append(params) }
        windows.open(inputs.earlierSpec)
        let generation = try #require(sent.last?["gen"] as? UInt64)
        let rows: [[String: Any]] = [
            ["key": "codex:1", "sessionId": "1", "harness": "codex", "title": "one", "updatedMs": 2_000],
            ["key": "codex:2", "sessionId": "2", "harness": "codex", "title": "two", "updatedMs": 1_000]
        ]
        let full: [String: Any] = ["window": SidebarChatHistoryFeed.earlierWindow, "gen": NSNumber(value: generation),
                                   "revision": NSNumber(value: 1), "full": true, "keys": ["codex:1", "codex:2"], "rows": rows,
                                   "hasMore": true]
        windows.apply(try #require(AcpmuxChatWindows.Update(params: full)))
        let earlier = windows.window(SidebarChatHistoryFeed.earlierWindow)
        #expect(earlier.hasMore)
        let state = SidebarChatHistoryFeed.state(earlier: earlier.rows, more: earlier.hasMore, pinned: [], inputs: inputs)
        #expect(state.earlier.map(\.id) == ["codex:1", "codex:2"])
        #expect(state.hasMore)
        var last = full
        last["revision"] = NSNumber(value: 2)
        last["full"] = false
        last["rows"] = [[String: Any]]()
        last["hasMore"] = false
        windows.apply(try #require(AcpmuxChatWindows.Update(params: last)))
        #expect(!earlier.hasMore)
        #expect(!SidebarChatHistoryFeed.state(earlier: earlier.rows, more: earlier.hasMore, pinned: [], inputs: inputs).hasMore)
    }

    @Test func earlierSaysLoadingUntilAcpmuxFirstSendsItsRows() throws {
        let inputs = SidebarChatHistoryFeed.Inputs(live: [], pinned: [], limit: 3, folded: false)
        let windows = AcpmuxChatWindows()
        var sent: [[String: any Sendable]] = []
        windows.connected { (_: String, params: [String: any Sendable]) in sent.append(params) }
        windows.open(inputs.earlierSpec)
        let generation = try #require(sent.last?["gen"] as? UInt64)
        windows.requestNotReady(SidebarChatHistoryFeed.earlierWindow, generation: generation)
        let earlier = windows.window(SidebarChatHistoryFeed.earlierWindow)
        #expect(!earlier.hasAnswered)
        let waiting = SidebarChatHistoryFeed.state(earlier: earlier.rows, more: earlier.hasMore, pinned: [], inputs: inputs,
                                                   loading: !earlier.hasAnswered)
        #expect(waiting.hasEarlier && waiting.showsLoading)
        let m = SidebarLayoutMetrics.standard
        #expect(waiting.earlierHeight(m) == m.sectionHeaderHeight + m.rowHeight + m.rowSpacing)
        let history = SidebarChatHistory(defaults: try Self.defaults())
        let host = Self.host(.earlier, history: history)
        host.show(waiting, metrics: m, width: 240)
        #expect(host.block?.tail == .loading)
        #expect(host.block?.height == waiting.earlierHeight(m))
        let limit = history.limit
        #expect(host.tailView.accessibilityPerformPress() == false)
        host.showMore()
        #expect(history.limit == limit, "the Loading row asks for no page")

        let full: [String: Any] = ["window": SidebarChatHistoryFeed.earlierWindow, "gen": NSNumber(value: generation),
                                   "revision": NSNumber(value: 1), "full": true, "keys": [String](), "rows": [[String: Any]](),
                                   "hasMore": false]
        windows.apply(try #require(AcpmuxChatWindows.Update(params: full)))
        #expect(earlier.hasAnswered)
        let empty = SidebarChatHistoryFeed.state(earlier: earlier.rows, more: earlier.hasMore, pinned: [], inputs: inputs,
                                                 loading: !earlier.hasAnswered)
        #expect(!empty.hasEarlier && !empty.showsLoading)
        #expect(!Self.make(Self.chats(2), folded: true).showsLoading)
        #expect(!SidebarChatHistoryState(earlierFolded: true, loading: true).showsLoading)
    }

    @Test func historyRowsCarryHarnessMarksAndStableFallbackColours() throws {
        let host = Self.host(.earlier, history: SidebarChatHistory(defaults: try Self.defaults()))
        let codex = SidebarHistoryChat(id: "codex:1", title: "same title", updatedAt: Self.start, harness: "codex")
        let unknown = SidebarHistoryChat(id: "acme:1", title: "same title", updatedAt: Self.start, harness: "acme-agent")
        host.show(SidebarChatHistoryState(earlier: [codex]), metrics: .standard, width: 240)
        let row = try #require(host.block?.rows.first)
        #expect(row.harness == "codex")
        #expect(row.fallbackColor == nil)
        #expect(row.title == "same title")
        host.show(SidebarChatHistoryState(earlier: [unknown]), metrics: .standard, width: 240)
        let other = try #require(host.block?.rows.first)
        #expect(other.harness == "acme-agent")
        let expected = host.performWithTheme { GroupColor.unset(id: "acme-agent").markColor }
        #expect(other.fallbackColor == expected)
    }
}
