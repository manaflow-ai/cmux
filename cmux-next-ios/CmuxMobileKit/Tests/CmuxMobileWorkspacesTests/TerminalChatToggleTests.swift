#if os(iOS) && canImport(CmuxMobileLinkFFI)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileWorkspaces

/// Toggle Terminal and Chat on the phone (Leo, 2026-11-12: terminal and GUI are two live views of one
/// harness session, instant both ways; Leo, 2026-11-15: a terminal opens on its terminal). The
/// decisions are Rust's (cmux-mobile-link-ffi `terminal_chat.rs`); these check the binding: the facts
/// the tab source reads, the face it shows and what a tap on the control does.
@MainActor @Suite(.serialized)
struct TerminalChatToggleTests {
    /// A Mac whose acpmux lists `listings`, and that answers a View Only chat request with `answer`.
    @MainActor final class PairBackend: WorkspaceCreationBackend, TerminalChatBackend {
        var listings: [TerminalChatListing]
        var answer: TerminalChatOpen
        var asked: [String] = []
        init(listings: [TerminalChatListing] = [], answer: TerminalChatOpen = .refused) {
            self.listings = listings
            self.answer = answer
        }
        func canCreate(on macID: String) -> Bool { true }
        func options(on macID: String) -> WorkspaceCreationOptions { .basic }
        func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
        func terminalChatListings(on macID: String) -> [TerminalChatListing] { listings }
        func openTerminalChat(harness: String, session: String, terminalTabID: String, on macID: String) async throws -> TerminalChatOpen {
            asked.append("\(harness) \(session) \(terminalTabID)")
            return answer
        }
    }

    static func terminal(_ id: String, agent: String?, session: String?) -> WorkspaceTab {
        var tab = WorkspaceTab(id: id, kind: .terminal, title: "zsh", subtitle: "~/p", harness: agent)
        tab.linkIDs = WorkspaceTab.LinkIDs(tab: "tab_\(id)", harnessSession: session)
        return tab
    }

    static func chat(_ id: String, session: String) -> WorkspaceTab {
        var tab = WorkspaceTab(id: id, kind: .agent, title: "Claude", harness: "claude")
        tab.linkIDs = WorkspaceTab.LinkIDs(tab: "tab_\(id)", agentSession: session)
        return tab
    }

    /// A tab source with Settings → Terminal → Terminal and Chat Toggle `on` (off by default).
    static func make(_ backend: PairBackend, tabs: [WorkspaceTab], toggleOn on: Bool = true) -> (AppStore, WorkspaceTabsSource) {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        store.workspaces = [Workspace(id: "w", macID: "mac", title: "relay", directory: "~/p", tabs: tabs, lastActivityAt: Date())]
        let source = WorkspaceTabsSource(store: store, workspaceID: "w", creator: WorkspaceCreator(store: store, backend: backend))
        source.terminalChatToggleOn = { on }
        return (store, source)
    }

    // Leo, 2026-11-17: "On the iOS... like the toggle js just so a** rn it needs more baking tiem". Off (the
    // default), a pair offers no Show Chat / Show Terminal row, shows its own face and asks the Mac for nothing.
    @Test func theToggleIsOffByDefault() throws {
        #expect(!CmuxMobilePreferences.terminalChatToggle(UserDefaults(suiteName: "terminal-chat-toggle-\(UUID())")!))
        let backend = PairBackend(listings: [Self.watch], answer: .chat("w-9"))
        let (_, source) = Self.make(backend, tabs: [Self.terminal("s1", agent: "claude", session: "h-1"), Self.chat("c1", session: "a-1")],
                                    toggleOn: false)
        let workspace = try #require(source.workspace)
        for id in ["s1", "c1"] {
            let tab = try #require(source.workspaceTab(id))
            #expect(!source.pairFaces(tab, in: workspace).offered)
            #expect(source.terminalChatItems(tab, in: workspace).isEmpty)
            #expect(!source.showsChatFace(tab, in: workspace))
            #expect(source.terminalChatTitleAction(tab, in: workspace) == nil)
        }
        source.openTerminalChatIfNeeded("s1")
        source.swapTerminalChat("s1", to: .chat)
        #expect(backend.asked.isEmpty)
        #expect(!source.showsChatFace(try #require(source.workspaceTab("s1")), in: workspace))
    }

    static func settle(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    static let watch = TerminalChatListing(sessionID: "a-1", harness: "claude", agentSessionID: "h-1", watching: true, status: "idle")

    @Test func aClaudeTerminalOpensOnItsTerminalAndSwapsBothWaysInPlace() throws {
        let backend = PairBackend(listings: [Self.watch])
        let (_, source) = Self.make(backend, tabs: [Self.terminal("s1", agent: "claude-code", session: "h-1")])
        let workspace = try #require(source.workspace)
        let tab = try #require(source.workspaceTab("s1"))
        #expect(source.pairFaces(tab, in: workspace).offered)
        // The terminal is the default face (Leo, 2026-11-15); its chat face is the Mac's View Only
        // chat of the session, kept ready: nothing to ask for.
        #expect(!source.showsChatFace(tab, in: workspace))
        #expect(source.terminalChatSessionID(tab, in: workspace) == "a-1")
        source.openTerminalChatIfNeeded("s1")
        #expect(backend.asked.isEmpty)
        // Both ways, the same tab: a face flag, no new tab, no request.
        source.swapTerminalChat("s1", to: .chat)
        #expect(source.showsChatFace(tab, in: workspace))
        source.swapTerminalChat("s1", to: .terminal)
        #expect(!source.showsChatFace(tab, in: workspace))
        source.swapTerminalChat("s1", to: .chat)
        #expect(source.showsChatFace(tab, in: workspace))
        #expect(source.activeTabID == "s1")
        // The page menu's row is the other face.
        #expect(source.terminalChatItems(tab, in: workspace).map(\.title) == ["Show Terminal"])
    }

    /// Leo, 2026-11-18: "I fucking hate the toggle placement ... you kind of just slapped it on the top
    /// ... somewhere in the vicinity kind of makes sense ... I don't know if you want it shown all the
    /// time". The control is the top bar pill's trailing button (gallery variant A), named for the face
    /// it shows next, and a tap swaps in place; the page menu's row stays. Off a pair there is none.
    @Test func thePillsTrailingButtonShowsTheOtherFaceAndSwaps() throws {
        let backend = PairBackend(listings: [Self.watch])
        let (_, source) = Self.make(backend, tabs: [Self.terminal("s1", agent: "claude", session: "h-1"),
                                                    Self.terminal("s2", agent: nil, session: nil)])
        let workspace = try #require(source.workspace)
        let tab = try #require(source.workspaceTab("s1"))
        let onTerminal = try #require(source.terminalChatTitleAction(tab, in: workspace))
        #expect(onTerminal.title == "Show Chat" && onTerminal.systemImage == "bubble.left")
        onTerminal.action()
        #expect(source.showsChatFace(tab, in: workspace))
        let onChat = try #require(source.terminalChatTitleAction(tab, in: workspace))
        #expect(onChat.title == "Show Terminal" && onChat.systemImage == "terminal")
        onChat.action()
        #expect(!source.showsChatFace(tab, in: workspace))
        #expect(source.terminalChatItems(tab, in: workspace).map(\.title) == ["Show Chat"])
        // A plain terminal is no pair: its slot keeps Fit to Phone.
        let plain = try #require(source.workspaceTab("s2"))
        #expect(source.terminalChatTitleAction(plain, in: workspace) == nil)
    }

    /// A terminal whose pill offers Fit to Phone (Leo asked for it on its own: one tap away).
    @MainActor final class FitTerminal: TerminalTabContent {
        func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView { AnyView(EmptyView()) }
        func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView { AnyView(EmptyView()) }
        func titleAction(for tab: WorkspaceTab, in workspace: Workspace) -> TerminalTabAction? {
            TerminalTabAction(title: "Fit to Phone", systemImage: "iphone") {}
        }
    }

    /// Fit to Phone keeps the capsule's end; on a Claude Code or Codex terminal, Show Chat sits
    /// beside it, so both are one tap away. On the chat face, and off a pair, the bar has one item.
    @Test func showChatSitsBesideFitToPhoneNotInItsPlace() throws {
        let backend = PairBackend(listings: [Self.watch])
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        store.workspaces = [Workspace(id: "w", macID: "mac", title: "relay", directory: "~/p",
                                      tabs: [Self.terminal("s1", agent: "claude", session: "h-1"),
                                             Self.terminal("s2", agent: nil, session: nil)], lastActivityAt: Date())]
        let source = WorkspaceTabsSource(store: store, workspaceID: "w", terminal: FitTerminal(), sessions: AgentSessionDirectory(),
                                         creator: WorkspaceCreator(store: store, backend: backend))
        source.terminalChatToggleOn = { true }
        let workspace = try #require(source.workspace)
        let pair = try #require(source.workspaceTab("s1"))
        let kitPair = source.kitTab(pair, in: workspace)
        #expect(source.titleActions(for: kitPair).map(\.id) == ["toggleTerminalChat", "terminal.fitToPhone"])
        #expect(source.titleAction(for: kitPair)?.id == "terminal.fitToPhone")
        source.swapTerminalChat("s1", to: .chat)
        #expect(source.titleActions(for: source.kitTab(pair, in: workspace)).map(\.title) == ["Show Terminal"])
        let plain = try #require(source.workspaceTab("s2"))
        #expect(source.titleActions(for: source.kitTab(plain, in: workspace)).map(\.id) == ["terminal.fitToPhone"])
        source.terminalChatToggleOn = { false }
        source.swapTerminalChat("s1", to: .terminal)
        #expect(source.titleActions(for: source.kitTab(pair, in: workspace)).map(\.id) == ["terminal.fitToPhone"])
    }

    /// A terminal that records the prompts typed into it, or refuses them (not attached).
    @MainActor final class PromptTerminal: TerminalTabContent {
        var takes = true
        var typed: [String] = []
        var interrupted: [String] = []
        func interruptAgent(for tab: WorkspaceTab, in workspace: Workspace) -> Bool {
            guard takes else { return false }
            interrupted.append(tab.id)
            return true
        }
        func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView { AnyView(EmptyView()) }
        func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView { AnyView(EmptyView()) }
        func sendPrompt(_ text: String, for tab: WorkspaceTab, in workspace: Workspace) -> Bool {
            guard takes else { return false }
            typed.append("\(tab.id): \(text)")
            return true
        }
    }

    /// Leo, 2026-11-16: "it's not usable like the regular gui". The Chat face has the regular
    /// chat's composer; its View Only chat takes no prompt, so a prompt is typed into the terminal.
    @Test func aPromptOnTheChatFaceIsTypedIntoItsTerminal() throws {
        let backend = PairBackend(listings: [Self.watch])
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        store.workspaces = [Workspace(id: "w", macID: "mac", title: "relay", directory: "~/p",
                                      tabs: [Self.terminal("s1", agent: "claude-code", session: "h-1")], lastActivityAt: Date())]
        let terminal = PromptTerminal()
        let source = WorkspaceTabsSource(store: store, workspaceID: "w", terminal: terminal, sessions: AgentSessionDirectory(),
                                         creator: WorkspaceCreator(store: store, backend: backend))
        source.terminalChatToggleOn = { true }
        let workspace = try #require(source.workspace)
        let tab = try #require(source.workspaceTab("s1"))
        source.swapTerminalChat("s1", to: .chat)
        #expect(source.showsChatFace(tab, in: workspace))
        let chat = try #require(source.terminalChatStore(tab, in: workspace))
        chat.send(prompt: "  fix the build  ")
        #expect(terminal.typed == ["s1: fix the build"])
        #expect(chat.clientError == nil)
        // Stop interrupts the terminal's turn, not the View Only chat.
        chat.cancel()
        #expect(terminal.interrupted == ["s1"])
        // A terminal that cannot take it now: the draft comes back, with why.
        terminal.takes = false
        chat.send(prompt: "and the tests")
        #expect(terminal.typed == ["s1: fix the build"])
        #expect(chat.returnedDraft?.text == "and the tests")
        #expect(chat.clientError == AgentChatStore.terminalNotTakingPromptNotice)
        // The model and mode belong to the terminal's agent: the View Only chat does not change them.
        chat.setModel("opus")
        #expect(chat.clientError == AgentChatStore.terminalSettingsNotice)
        chat.setMode("plan")
        #expect(chat.clientError == AgentChatStore.terminalSettingsNotice)
    }

    @Test func aTerminalWithNoChatAsksTheMacForTheViewOnlyChatOnce() async throws {
        let backend = PairBackend(answer: .chat("w-9"))
        let (_, source) = Self.make(backend, tabs: [Self.terminal("s1", agent: "codex", session: "h-2")])
        let workspace = try #require(source.workspace)
        let tab = try #require(source.workspaceTab("s1"))
        source.openTerminalChatIfNeeded("s1")
        source.openTerminalChatIfNeeded("s1")
        await Self.settle { source.terminalChatSessionID(tab, in: workspace) != nil }
        #expect(backend.asked == ["codex h-2 s1"])
        #expect(source.terminalChatSessionID(tab, in: workspace) == "w-9")
        #expect(!source.showsChatFace(tab, in: workspace))
        source.swapTerminalChat("s1", to: .chat)
        #expect(source.showsChatFace(tab, in: workspace))
    }

    @Test func aMacThatRefusesAPhoneAViewOnlyChatLeavesOnlyTheTerminal() async throws {
        let backend = PairBackend(answer: .refused)
        let (_, source) = Self.make(backend, tabs: [Self.terminal("s1", agent: "claude", session: "h-3"),
                                                    Self.terminal("s2", agent: "claude", session: "h-4")])
        let workspace = try #require(source.workspace)
        let tab = try #require(source.workspaceTab("s1"))
        source.openTerminalChatIfNeeded("s1")
        await Self.settle { source.terminalChatRefusingMacs.contains("mac") }
        let faces = source.pairFaces(tab, in: workspace)
        // No toggle a tap cannot follow: no row, no toast.
        #expect(!faces.offered && !faces.chatEnabled && faces.defaultFace == .terminal)
        #expect(source.terminalChatItems(tab, in: workspace).isEmpty)
        #expect(!source.showsChatFace(tab, in: workspace))
        source.swapTerminalChat("s1", to: .chat)
        #expect(source.toastText == nil)
        // The Mac is not asked again, for this terminal or another.
        source.openTerminalChatIfNeeded("s2")
        await Self.settle { false }
        #expect(backend.asked.count == 1)
        // Once the Mac opens the chat (its own Toggle), the chat face is back.
        backend.listings = [TerminalChatListing(sessionID: "a-3", harness: "claude", agentSessionID: "h-3", watching: true, status: "idle")]
        #expect(source.pairFaces(tab, in: workspace).chatEnabled)
        source.swapTerminalChat("s1", to: .chat)
        #expect(source.showsChatFace(tab, in: workspace))
    }

    @Test func aChatOfATerminalsSessionRevealsThatTerminal() throws {
        let backend = PairBackend(listings: [Self.watch])
        let (_, source) = Self.make(backend, tabs: [Self.chat("c1", session: "a-1"), Self.terminal("s1", agent: "claude", session: "h-1")])
        let workspace = try #require(source.workspace)
        let chat = try #require(source.workspaceTab("c1"))
        let terminal = try #require(source.workspaceTab("s1"))
        let faces = source.pairFaces(chat, in: workspace)
        #expect(faces.offered && faces.terminalEnabled)
        source.activate("c1")
        source.swapTerminalChat("c1", to: .terminal)
        #expect(source.activeTabID == "s1")
        #expect(!source.showsChatFace(terminal, in: workspace))
    }

    // Leo, 2026-11-17: "bro this is pretty goofy / why is this even a behaviour that happens / just... stop showijg
    // the toggle on gui." A chat no terminal runs shows no toggle, so "No terminal runs this chat" never shows.
    @Test func aChatNoTerminalRunsShowsNoToggle() throws {
        let backend = PairBackend(listings: [Self.watch])
        let (_, source) = Self.make(backend, tabs: [Self.chat("c1", session: "a-1")])
        let workspace = try #require(source.workspace)
        let chat = try #require(source.workspaceTab("c1"))
        let faces = source.pairFaces(chat, in: workspace)
        #expect(!faces.offered && !faces.terminalEnabled)
        #expect(source.terminalChatItems(chat, in: workspace).isEmpty)
        source.activate("c1")
        source.swapTerminalChat("c1", to: .terminal)
        #expect(source.activeTabID == "c1")
        #expect(source.toastText == nil)
    }

    @Test func aPlainTerminalOrAnAgentAcpmuxCannotAdoptHasNoControl() throws {
        let backend = PairBackend(listings: [Self.watch])
        let (_, source) = Self.make(backend, tabs: [Self.terminal("s1", agent: nil, session: nil),
                                                    Self.terminal("s2", agent: "opencode", session: "h-1")])
        let workspace = try #require(source.workspace)
        for id in ["s1", "s2"] {
            let tab = try #require(source.workspaceTab(id))
            #expect(!source.pairFaces(tab, in: workspace).offered)
            #expect(!source.showsChatFace(tab, in: workspace))
            #expect(source.terminalChatItems(tab, in: workspace).isEmpty)
        }
    }
}
#endif
