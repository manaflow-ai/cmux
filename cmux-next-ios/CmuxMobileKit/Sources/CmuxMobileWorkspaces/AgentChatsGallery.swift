#if DEBUG && os(iOS)
import CmuxMobileModel
import SwiftUI

/// The Chats list (``AgentChatsList``, on the shared ``PagedList``) on fixed chats, for screenshots
/// and UI tests of every state (verify/paged-list.md). Scenarios: `pages` (three pages of 20 chats,
/// 0.6 s each, then the end), `edgefail` (the second page fails once; Try Again reads it), `slow`
/// (6 s older pages: the edge's spinner), `stall` (older pages never answer: the spinner stays while a
/// test looks at it), `empty`, `firstfail` (no chats: the screen's failure),
/// `dupes` (the first page sends one chat twice), `emptythenone` (empty until a pull to refresh reads one chat),
/// `live` (CHATS-LIVE: the toolbar's Work button has `chat-0` start working, then need you, and its New
/// button starts a chat on the Mac, each told to the open list as acpmux tells a phone),
/// `huge` (5,000 chats, 100 a page), `s500` (500 chats, 100 a page: the perf run's list), `index` (every chat on the Mac from its device chat index:
/// Claude Code, Codex and other agents' chats, some never opened in cmux, searched by the Mac).
public struct AgentChatsGallery: View {
    @State private var model: AgentChatsModel
    /// Held here: the model keeps its backend weakly, as the app's workspace source owns the real one.
    @State private var backend: GalleryChatsBackend
    /// The chat a tap opened, and how (a UI test reads it: the gallery has no workspace to open it in).
    @State private var opened: String?

    public init(scenario: String) {
        let backend = GalleryChatsBackend(scenario: scenario)
        _backend = State(initialValue: backend)
        _model = State(initialValue: AgentChatsModel(macID: "gallery", backend: backend, memory: nil))
    }

    public var body: some View {
        NavigationStack {
            Group {
                switch model.phase {
                case .loaded:
                    AgentChatsList(model: model, macName: "Studio Mac",
                                   openHere: { chat in opened = Self.opening(chat, new: false); return nil },
                                   openNew: { chat in opened = Self.opening(chat, new: true); return nil })
                case .loading:
                    ProgressView()
                case .failed(let message):
                    ContentUnavailableView("Couldn't load chats", systemImage: "exclamationmark.triangle", description: Text(message))
                        .accessibilityIdentifier("agentChats.failed")
                }
            }
            .navigationTitle("Agent Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if backend.scenario == "live" {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button("Work") { backend.work() }
                            .accessibilityIdentifier("agentChats.gallery.work")
                        Button("New") { backend.startChat() }
                            .accessibilityIdentifier("agentChats.gallery.new")
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let opened {
                Text(opened)
                    .font(.footnote)
                    .padding(8)
                    .background(.thinMaterial, in: .capsule)
                    .padding(.bottom, 24)
                    .accessibilityIdentifier("agentChats.gallery.opened")
            }
        }
        .task { await model.load() }
    }

    /// What opening `chat` does on a Mac: a running chat's session joins the workspace; another
    /// resumes as its agent does (an adopted session, or its resume line in a terminal).
    static func opening(_ chat: AgentChatListing, new: Bool) -> String {
        let place = new ? "a new workspace" : "this workspace"
        switch chat.origin {
        case .session: return "Opened \(chat.id) in \(place)"
        case .index(_, let session?, _): return "Joined \(session) for \(chat.id) in \(place)"
        case .index(_, nil, let resume): return "Resumed \(chat.id) (\(resume)) in \(place)"
        }
    }
}

@MainActor
@Observable
final class GalleryChatsBackend: AgentChatsBackend {
    let scenario: String
    @ObservationIgnored private var failed = false
    @ObservationIgnored private var firstReads = 0
    /// `live`: the chats started on the gallery's Mac since it opened (newest first), each chat's
    /// state as told, and which chat each revision was about.
    private var revision = 0
    @ObservationIgnored private var started: [AgentChatListing] = []
    @ObservationIgnored private var told: [AgentChatLive] = []

    init(scenario: String) { self.scenario = scenario }

    struct Refused: LocalizedError {
        var errorDescription: String? { "The gallery's Mac couldn't list its chats." }
    }

    func canListAgentChats(on macID: String) -> Bool { true }

    func searchesAgentChats(on macID: String) -> Bool { scenario == "index" || scenario == "huge" }

    func agentChats(on macID: String, cursor: String?, query: String) async throws -> AgentChatPage {
        var page = try await agentChats(on: macID, cursor: cursor)
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return page }
        page.chats = page.chats.filter { chat in
            words.allSatisfy { (chat.displayTitle + "\n" + chat.cwd).range(of: $0, options: [.caseInsensitive]) != nil }
        }
        return page
    }

    func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
        // motion: not an animation; the gallery's Mac answers after a network-like delay.
        try await Task.sleep(for: cursor == nil ? .milliseconds(600)
                             : scenario == "stall" ? .seconds(600) : scenario == "slow" ? .seconds(6) : .milliseconds(600))
        if scenario == "firstfail" { throw Refused() }
        if scenario == "empty" { return AgentChatPage(chats: [], nextCursor: nil) }
        if scenario == "emptythenone", cursor == nil {
            firstReads += 1
            if firstReads == 1 { return AgentChatPage(chats: [], nextCursor: nil) }
        }
        let start = cursor.flatMap(Int.init) ?? 0
        if scenario == "edgefail", start == 20, !failed {
            failed = true
            throw Refused()
        }
        let harnesses = ["claude", "codex", "claude", "gemini"]
        let titles = ["Fix the paged list's anchor", "Ship iOS infinite scroll", "Review #45778", "Agent chats search",
                      "Workspace sidebar groups", "Dark mode pass", "Composer keyboard pin", "Feed pagination plan"]
        let statuses = ["idle", "running", "waiting", "idle", "idle"]
        let pageSize = scenario == "huge" || scenario == "s500" ? 100 : 20
        let total = scenario == "huge" ? 5_000 : scenario == "s500" ? 500 : 60
        let count = scenario == "emptythenone" ? 1 : min(pageSize, max(0, total - start))
        var chats = (start..<(start + count)).map { n in
            AgentChatListing(id: "chat-\(n)", title: "\(titles[n % titles.count]) \(n)", harness: harnesses[n % harnesses.count],
                             cwd: "/Users/aziz/Development/cmux/worktrees/task-\(n % 7)", status: statuses[n % statuses.count],
                             updatedAt: Date(timeIntervalSinceReferenceDate: 815_000_000 - Double(n) * 3_600), archived: false)
        }
        if scenario == "index" {
            // The device index: every agent's chats, in any folder; a third run in cmux now.
            let agents = ["claude-code", "codex", "gemini", "opencode", "cursor-agent"]
            let folders = ["/Users/aziz/Development/cmux", "/Users/aziz/Documents/notes", "/Users/aziz", "/opt/homebrew", "/Users/aziz/.config"]
            chats = (start..<(start + count)).map { n in
                let agent = agents[n % agents.count]
                let key = "\(agent):0199-\(String(format: "%04d", n))"
                let running = n % 3 == 0 ? "sess-\(n)" : nil
                return AgentChatListing(id: key, title: "\(titles[n % titles.count]) \(n)",
                                        harness: agent == "claude-code" ? "claude" : agent, cwd: folders[n % folders.count],
                                        status: running == nil ? "idle" : statuses[n % statuses.count],
                                        updatedAt: Date(timeIntervalSinceReferenceDate: 815_000_000 - Double(n) * 3_600), archived: false,
                                        origin: .index(key: key, session: running, resume: n % 7 == 6 ? "argv" : "adopt"))
            }
        }
        if scenario == "dupes", start == 0 { chats.insert(chats[3], at: 7) }
        if scenario == "live" {
            chats = chats.map { chat in told.last { $0.id == chat.id }.map(chat.applying) ?? chat }
            if start == 0 { chats = started + chats }
        }
        let end = start + count
        return AgentChatPage(chats: chats, nextCursor: end < total && count == pageSize ? String(end) : nil)
    }

    /// `live`: `chat-0` starts working, then needs you, then works again.
    func work() {
        let status = told.last { $0.id == "chat-0" }?.status == "running" ? "waiting" : "running"
        tell(AgentChatLive(id: "chat-0", title: "Fix the paged list's anchor 0", status: status,
                           updatedAt: Date(timeIntervalSinceReferenceDate: 815_000_000 + Double(revision)), lastPrompt: nil,
                           archived: false, local: true))
    }

    /// `live`: a chat starts on the Mac, newest of all.
    func startChat() {
        let n = started.count + 1
        let chat = AgentChatListing(id: "chat-new-\(n)", title: "Started on the Mac \(n)", harness: n % 2 == 0 ? "codex" : "claude",
                                    cwd: "/Users/aziz/Development/cmux", status: "running",
                                    updatedAt: Date(timeIntervalSinceReferenceDate: 815_100_000 + Double(n) * 60), archived: false)
        started.insert(chat, at: 0)
        tell(AgentChatLive(id: chat.id, title: chat.title, status: chat.status, updatedAt: chat.updatedAt, lastPrompt: nil,
                           archived: false, local: true))
    }

    private func tell(_ live: AgentChatLive) {
        told.append(live)
        revision += 1
    }

    func agentChatsRevision(on macID: String) -> Int { revision }
    func agentChatChanges(on macID: String, since revision: Int) -> AgentChatChanges {
        AgentChatChanges(revision: self.revision, ids: Set(told.suffix(max(0, self.revision - revision)).map(\.id)))
    }
    func liveAgentChat(_ id: String, on macID: String) -> AgentChatLive? { told.last { $0.id == id } }

    func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab { throw Refused() }
    func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace { throw Refused() }
    func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing {
        var changed = chat
        changed.archived = archived
        return changed
    }
    func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab { throw Refused() }
    func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {}
    func launchAgentTeams(_ teams: AgentTeamsLaunch, beside tab: WorkspaceTab?, folder: String?,
                          in workspace: Workspace) async throws -> WorkspaceTab { throw Refused() }
}
#endif
