import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextWorkspaceNaming
import Testing

/// The name each sidebar row shows reaches its daemon as the workspace's `label` (`workspace-label-v1`), which the
/// iPhone app shows as the workspace's name (Aziz, 2026-12-18: iOS showed `workspace-83` for a workspace the sidebar
/// named after its front tab). The label here is the one the row and titlebar read
/// (`WorkspaceAutoNameReader.titlebarName`, what `AppServices.shownWorkspaceName` calls), for every way a row is
/// named: an explicit title, a terminal, a CLI agent's terminal title, an agent chat, the active tab switching and
/// a rename on the Mac.
@MainActor
struct WorkspaceLabelPublisherTests {
    private static let host = "install:workspace-label"

    private static func terminal(_ surface: UInt64, title: String?, cwd: String? = nil) -> TabSnapshot {
        var tab = TabSnapshot(surface: SurfaceID(rawValue: surface), kind: .pty, title: title ?? "")
        tab.cwd = cwd
        return tab
    }

    private static func chat(_ surface: UInt64, session: String = "s1") -> TabSnapshot {
        var tab = TabSnapshot(surface: SurfaceID(rawValue: surface), kind: .conversation, title: "about:blank")
        tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: host, session: session, harness: "claude"))
        return tab
    }

    @MainActor
    private final class Fixture {
        let turns = AgentTurnStateStore()
        let workspace: WorkspaceModel
        /// The tab the window selected in pane 1, by its index; nil for the pane's own active tab.
        var selected: Int?
        var listed = true
        var generation: DaemonGeneration?
        var sent: [String] = []
        var queues = true
        var failures: [@MainActor @Sendable () -> Void] = []
        private var tabs: [TabSnapshot]

        init(name: String = "workspace-83", title: String? = nil, tabs: [TabSnapshot]) {
            self.tabs = tabs
            workspace = WorkspaceModel(Self.snapshot(name: name, source: .auto, revision: 0, title: title, label: nil, tabs: tabs))
            turns.localHost = WorkspaceLabelPublisherTests.host
        }

        static func snapshot(name: String, source: WorkspaceNameSource, revision: UInt64, title: String?, label: String?,
                             tabs: [TabSnapshot]) -> WorkspaceSnapshot {
            let pane = PaneSnapshot(id: 1, activeTab: 0, tabs: tabs)
            var snapshot = WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "label-test"), name: name, nameSource: source,
                                             nameRevision: revision, screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])])
            snapshot.title = title
            snapshot.label = label
            return snapshot
        }

        /// What the daemon lists after a change: the same workspace with these fields.
        func update(name: String? = nil, source: WorkspaceNameSource? = nil, revision: UInt64? = nil, title: String?? = nil,
                    label: String?? = nil, tabs: [TabSnapshot]? = nil) {
            if let tabs { self.tabs = tabs }
            workspace.update(Self.snapshot(name: name ?? workspace.name, source: source ?? workspace.nameSource,
                                           revision: revision ?? workspace.nameRevision, title: title ?? workspace.title,
                                           label: label ?? workspace.label, tabs: self.tabs))
        }

        /// The daemon confirms the last label sent (`workspace-presentation-changed`).
        func confirm() { update(label: .some(sent.last)) }

        func chatTitle(_ title: String, session: String = "s1") {
            let summary: [String: Any] = ["title": title, "titleSource": "generated"]
            turns.apply(session: session, state: nil, lastMessage: nil, muted: false, title: AgentTurnStates.title(summary),
                        generatedTitle: AgentTurnStates.title(summary, includingPrompt: false), detail: nil)
        }

        lazy var reader = WorkspaceAutoNameReader(
            enabled: { true }, isNewTabPage: { _ in false }, livePage: { _ in nil }, incognitoTitle: { _ in nil },
            terminal: { tab in .init(kind: .terminal, userName: tab.name, title: tab.titleText, pageTitle: nil, url: nil, cwd: tab.cwd) },
            turns: turns, hold: WorkspaceAutoNameHold())

        /// The row's name, as the sidebar row and titlebar read it.
        var rowName: String {
            reader.titlebarName(workspace) { [selected] pane in
                selected.flatMap { pane.tabs.indices.contains($0) ? pane.tabs[$0].id : nil }
            }
        }

        lazy var publisher = WorkspaceLabelPublisher(
            workspaces: { [weak self] in
                guard let self, listed else { return [] }
                return [.init(machineID: DaemonCommandScope.localMachine, workspace: workspace, daemonGeneration: generation)]
            },
            label: { [weak self] _ in self?.rowName ?? "" },
            send: { [weak self] _, publish, onFailure in
                guard let self, queues else { return false }
                sent.append(publish.label)
                failures.append(onFailure)
                return true
            })

        func publish() {
            for (shown, item) in publisher.pending() { publisher.apply(item, to: shown) }
        }
    }

    @Test func anExplicitTitleIsTheLabel() {
        let fixture = Fixture(title: "Release train", tabs: [Self.terminal(1, title: "npm test")])
        fixture.publish()
        #expect(fixture.sent == ["Release train"])
    }

    /// The reported case: an unnamed workspace reads as its terminal on the Mac, never as `workspace-83`.
    @Test func anUnnamedWorkspaceIsLabeledByItsTerminal() {
        let fixture = Fixture(tabs: [Self.terminal(1, title: "npm test", cwd: "/Users/me/cmux")])
        fixture.publish()
        #expect(fixture.sent == ["npm test"])
        // An idle shell names it after its folder.
        let idle = Fixture(tabs: [Self.terminal(1, title: "zsh", cwd: "/Users/me/cmux")])
        idle.publish()
        #expect(idle.sent == ["cmux"])
    }

    /// A CLI agent (Claude Code, Codex) titles its terminal with its task; the row and the label follow it.
    @Test func aCLIAgentTerminalLabelsByItsTask() {
        let fixture = Fixture(tabs: [Self.terminal(1, title: "Fix the login bug", cwd: "/Users/me/cmux")])
        fixture.publish()
        #expect(fixture.sent == ["Fix the login bug"])
        fixture.confirm()
        fixture.update(tabs: [Self.terminal(1, title: "Write the release notes", cwd: "/Users/me/cmux")])
        fixture.publish()
        #expect(fixture.sent == ["Fix the login bug", "Write the release notes"])
    }

    @Test func anAgentChatLabelsByItsTitle() {
        let fixture = Fixture(tabs: [Self.chat(1)])
        fixture.chatTitle("Checkmark next to agent status")
        fixture.publish()
        #expect(fixture.sent.last == "Checkmark next to agent status")
        #expect(fixture.sent.last == fixture.rowName)
    }

    @Test func switchingTheActiveTabMovesTheLabel() {
        let fixture = Fixture(tabs: [Self.terminal(1, title: "vim main.rs"), Self.terminal(2, title: "cargo test")])
        fixture.publish()
        #expect(fixture.sent == ["vim main.rs"])
        fixture.confirm()
        fixture.selected = 1
        fixture.publish()
        #expect(fixture.sent == ["vim main.rs", "cargo test"])
    }

    @Test func aRenameOnTheMacIsTheLabel() {
        let fixture = Fixture(tabs: [Self.terminal(1, title: "npm test")])
        fixture.publish()
        fixture.confirm()
        fixture.update(name: "Billing", source: .user, revision: 1)
        fixture.publish()
        #expect(fixture.sent == ["npm test", "Billing"])
        // Clearing an explicit title goes back to the name.
        fixture.confirm()
        fixture.update(title: .some("Billing v2"))
        fixture.publish()
        #expect(fixture.sent.last == "Billing v2")
    }

    /// The daemon's copy matches: nothing is sent (an app relaunch against a running daemon). A restarted daemon
    /// holds no label, so it gets one again.
    @Test func aLabelTheDaemonHoldsIsNotSentAgain() {
        let fixture = Fixture(tabs: [Self.terminal(1, title: "npm test")])
        fixture.update(label: .some("npm test"))
        fixture.publish()
        #expect(fixture.sent.isEmpty)
        fixture.update(label: .some(nil))
        fixture.publish()
        #expect(fixture.sent == ["npm test"])
    }

    /// One change sends one request while it is on its way; a failed send is released for the next change.
    @Test func aPendingLabelIsSentOnceAndAFailureIsReleased() {
        let fixture = Fixture(tabs: [Self.terminal(1, title: "npm test")])
        fixture.publish()
        fixture.publish()
        #expect(fixture.sent == ["npm test"])
        fixture.failures.last?()
        fixture.publish()
        #expect(fixture.sent == ["npm test", "npm test"])
        fixture.queues = false
        fixture.update(tabs: [Self.terminal(1, title: "npm run build")])
        fixture.publish()
        fixture.queues = true
        fixture.publish()
        #expect(fixture.sent == ["npm test", "npm test", "npm run build"])
    }

    /// Another Mac holds the row's label (the daemon keeps one publisher per workspace and refuses this one): one
    /// request, no loop. When the daemon's label changes (that Mac renamed it, or left and its label went), this
    /// Mac sends its own again.
    @Test func aRowAnotherMacHoldsIsAskedForOncePerChange() {
        let fixture = Fixture(tabs: [Self.terminal(1, title: "vim notes.md")])
        fixture.update(label: .some("npm test"))
        fixture.publish()
        fixture.publish()
        #expect(fixture.sent == ["vim notes.md"])
        fixture.update(label: .some(nil))
        fixture.publish()
        #expect(fixture.sent == ["vim notes.md", "vim notes.md"])
        fixture.confirm()
        fixture.publish()
        #expect(fixture.sent == ["vim notes.md", "vim notes.md"])
    }

    /// The label is compared as the daemon stores it (first non-blank line, trimmed, 512 scalars), so a row name
    /// the daemon trims is confirmed by its copy instead of being sent once per daemon run forever.
    @Test func aNameIsComparedAsTheDaemonStoresIt() {
        #expect(WorkspaceLabelPublisher.wireLabel("  vim foo.rs \r\nnext") == "vim foo.rs")
        #expect(WorkspaceLabelPublisher.wireLabel(" \n \n") == "")
        #expect(WorkspaceLabelPublisher.wireLabel("") == "")
        #expect(WorkspaceLabelPublisher.wireLabel("\r\n\n  second \n third") == "second")
        #expect(WorkspaceLabelPublisher.wireLabel(String(repeating: "é", count: 600)).unicodeScalars.count == 512)
        let fixture = Fixture(title: "  Release train  ", tabs: [Self.terminal(1, title: "npm test")])
        fixture.update(label: .some("Release train"))
        fixture.publish()
        #expect(fixture.sent.isEmpty)
    }
}
