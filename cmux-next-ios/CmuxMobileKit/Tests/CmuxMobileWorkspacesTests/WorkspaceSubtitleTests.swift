#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The line under an open workspace's title (Aziz, 2026-12-18, after a channel header's "5 members • 3
/// tabs"): what it says in each state, which part goes first when the bar is narrow, and that the
/// counts come from the workspace's own tabs.
@Suite struct WorkspaceSubtitleTests {
    typealias Facts = WorkspaceSubtitle.Facts

    static func texts(_ facts: Facts, _ style: WorkspaceSubtitle.Style = .status) -> [String] {
        WorkspaceSubtitle.lines(facts, style: style).map(\.text)
    }

    @Test func defaultIsAgentsFirst() {
        #expect(WorkspaceSubtitle.Style.default == .status)
        #expect(WorkspaceSubtitle.Style(switchValue: "") == .status)
        #expect(WorkspaceSubtitle.Style(switchValue: "nonsense") == .status)
        #expect(WorkspaceSubtitle.Style(switchValue: "counts") == .counts)
        #expect(DevSwitch.workspaceSubtitle.defaultValue == WorkspaceSubtitle.Style.default.rawValue)
        for style in WorkspaceSubtitle.Style.allCases {
            #expect(DevSwitch.workspaceSubtitle.allows(style.rawValue), "\(style)")
        }
        #expect(DevSwitches.named("workspace.subtitle") != nil, "the switch is in the catalog")
    }

    @Test func quietWorkspaceSaysItsMacAndTabs() {
        let facts = Facts(tabs: 5, macName: "MacBook Pro")
        #expect(Self.texts(facts) == ["MacBook Pro · 5 tabs", "5 tabs"])
    }

    @Test func agentsGoFirstAndTheMacGoesFirstWhenNarrow() {
        let facts = Facts(tabs: 6, waiting: 1, working: 2, agents: 3, macName: "MacBook Pro")
        #expect(Self.texts(facts) == [
            "1 waiting · 2 working · MacBook Pro · 6 tabs",
            "1 waiting · 2 working · 6 tabs",
            "1 waiting · 2 working",
            "1 waiting",
        ])
        let first = WorkspaceSubtitle.lines(facts, style: .status)[0]
        #expect(first.parts[0].tone == .attention, "what waits on the person is tinted")
        #expect(first.parts[1].tone == .secondary)
    }

    @Test func tabCountsReadNaturally() {
        #expect(Self.texts(Facts(tabs: 0, macName: "Mini")).first == "Mini · No tabs")
        #expect(Self.texts(Facts(tabs: 1, macName: "Mini")).first == "Mini · 1 tab")
        #expect(Self.texts(Facts(tabs: 120, macName: "Mini")).first == "Mini · 120 tabs")
    }

    @Test func macOfflineLeadsAndNamesIt() {
        let macOff = Facts(tabs: 3, waiting: 1, macName: "Studio", macOnline: false)
        #expect(Self.texts(macOff) == ["Studio offline · 1 waiting · 3 tabs", "Studio offline · 1 waiting", "Studio offline"])
        #expect(WorkspaceSubtitle.lines(macOff, style: .status)[0].parts[0].tone == .offline)
        #expect(Self.texts(Facts(tabs: 2, macName: "", macOnline: false)).first == "Mac offline · 2 tabs")
    }

    @Test func unknownMacLeavesNoEmptyPart() {
        #expect(Self.texts(Facts(tabs: 2, macName: "")) == ["2 tabs"])
        #expect(Self.texts(Facts(tabs: 2, macName: ""), .plain) == ["2 tabs"])
    }

    @Test func placeShowsMacAndBranch() {
        let facts = Facts(tabs: 4, waiting: 0, working: 1, agents: 1, macName: "MacBook Pro", branch: "feat-cmux-next")
        #expect(Self.texts(facts, .place) == [
            "MacBook Pro · feat-cmux-next · 4 tabs", "MacBook Pro · feat-cmux-next", "MacBook Pro",
        ])
        let waiting = Facts(tabs: 4, waiting: 2, macName: "MacBook Pro")
        #expect(Self.texts(waiting, .place).first == "2 waiting · MacBook Pro · 4 tabs")
    }

    @Test func countsIsTabsAndAgents() {
        #expect(Self.texts(Facts(tabs: 5, agents: 3, macName: "Mini"), .counts) == ["5 tabs · 3 agents", "5 tabs"])
        #expect(Self.texts(Facts(tabs: 5, agents: 1, macName: "Mini"), .counts).first == "5 tabs · 1 agent")
        #expect(Self.texts(Facts(tabs: 5, macName: "Mini"), .counts) == ["5 tabs"])
    }

    @Test func plainIsTheLineBefore() {
        #expect(Self.texts(Facts(tabs: 3, waiting: 2, macName: "MacBook Pro"), .plain) == ["MacBook Pro · 3 tabs"])
    }

    @Test func everyStyleAlwaysHasALine() {
        for style in WorkspaceSubtitle.Style.allCases {
            #expect(!Self.texts(Facts(tabs: 0, macName: ""), style).isEmpty, "\(style)")
        }
    }

    /// The phone's own connection is the app's notice to give (with its retry and quiet delay), never
    /// a second, unbounded one in this line.
    @Test func lineNeverSaysThePhoneIsOffline() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in ["WorkspaceSubtitle.swift", "WorkspaceSubtitleText.swift"] {
            let text = try String(contentsOf: url.appendingPathComponent("Sources/CmuxMobileWorkspaces/\(file)"), encoding: .utf8)
            #expect(!text.contains("isOffline"), "\(file)")
        }
    }

    @Test func accessibilityReadsTheWidestLine() {
        let facts = Facts(tabs: 6, waiting: 1, working: 2, macName: "MacBook Pro")
        #expect(WorkspaceSubtitle.accessibilityText(facts, style: .status) == "1 waiting · 2 working · MacBook Pro · 6 tabs")
    }

    @Test func factsCountTheWorkspacesTabs() {
        let workspace = Workspace(
            id: "ws", macID: "mac-1", title: "cmux", directory: "/src/cmux", branch: "  main ",
            tabs: [
                WorkspaceTab(id: "1", kind: .terminal, title: "zsh"),
                WorkspaceTab(id: "2", kind: .agent, title: "Claude", harness: "claude", agentStatus: .waiting, waitingFor: .permission),
                WorkspaceTab(id: "3", kind: .terminal, title: "codex", harness: "codex", agentStatus: .working),
                WorkspaceTab(id: "4", kind: .agent, title: "Idle", harness: "claude"),
                WorkspaceTab(id: "5", kind: .browser, title: "docs"),
            ],
            lastActivityAt: Date(timeIntervalSince1970: 0)
        )
        let mac = MacDevice(id: "mac-1", name: "MacBook Pro", isOnline: false)
        let facts = Facts(workspace: workspace, mac: mac)
        #expect(facts == Facts(tabs: 5, waiting: 1, working: 1, agents: 3, macName: "MacBook Pro", macOnline: false, branch: "main"))
        // No Mac listed: online, unnamed; a blank branch is no branch.
        var bare = workspace
        bare.branch = " "
        #expect(Facts(workspace: bare, mac: nil)
            == Facts(tabs: 5, waiting: 1, working: 1, agents: 3, macName: "", macOnline: true, branch: nil))
    }

    /// "<Mac> offline" waits the shared connection-quiet bound: the view's gate decides, not the listing.
    @MainActor @Test func macOfflineWaitsTheQuietBound() {
        #expect(WorkspaceSubtitle.macOfflineDelay == QuietStatusGate.threshold)
        let workspace = Workspace(id: "ws", macID: "m", title: "w", directory: "/", tabs: [], lastActivityAt: .distantPast)
        let listedOffline = MacDevice(id: "m", name: "Studio", isOnline: false)
        #expect(Facts(workspace: workspace, mac: listedOffline, macOfflineShown: false).macOnline, "not yet past the bound")
        #expect(!Facts(workspace: workspace, mac: listedOffline, macOfflineShown: true).macOnline)
        #expect(Self.texts(Facts(workspace: workspace, mac: listedOffline, macOfflineShown: false)).first == "Studio · No tabs")
    }
    /// The workspace's name leads every line and is the last thing left: on a tab's page the chip shows
    /// the tab's title and this line names the workspace, all the time.
    @Test func workspaceNameLeadsAndIsNeverDropped() {
        let facts = Facts(tabs: 4, waiting: 1, working: 2, macName: "Studio")
        let lines = WorkspaceSubtitle.lines(facts, style: .status, title: "cmux").map(\.text)
        #expect(lines.first == "cmux · 1 waiting · 2 working · Studio · 4 tabs")
        #expect(lines.last == "cmux")
        #expect(lines.allSatisfy { $0.hasPrefix("cmux") })
        #expect(lines.count == WorkspaceSubtitle.lines(facts, style: .status).count + 1)
        #expect(WorkspaceSubtitle.lines(facts, style: .status, title: "cmux").first?.parts.first?.tone == .title)
        #expect(WorkspaceSubtitle.accessibilityText(facts, style: .status, title: "cmux") == lines.first)
    }

    /// A Mac offline, too long to name in a chip, still says it before the name alone.
    @Test func macOfflineKeepsAShortFormUnderTheName() {
        let facts = Facts(tabs: 3, macName: "Aziz's Mac Studio", macOnline: false)
        let lines = WorkspaceSubtitle.lines(facts, style: .status, title: "cmux").map(\.text)
        #expect(lines.first == "cmux · Aziz's Mac Studio offline · 3 tabs")
        #expect(Array(lines.suffix(2)) == ["cmux · Mac offline", "cmux"])
    }

    /// No name (or a blank one): the facts alone, as before.
    @Test func blankWorkspaceNameLeavesTheFacts() {
        let facts = Facts(tabs: 2, macName: "Studio")
        #expect(WorkspaceSubtitle.lines(facts, style: .plain, title: "  ") == WorkspaceSubtitle.lines(facts, style: .plain))
        #expect(WorkspaceSubtitle.lines(facts, style: .plain, title: nil) == WorkspaceSubtitle.lines(facts, style: .plain))
        #expect(WorkspaceSubtitle.lines(facts, style: .plain, title: "w").map(\.text) == ["w · Studio · 2 tabs", "w"])
    }
}
#endif
