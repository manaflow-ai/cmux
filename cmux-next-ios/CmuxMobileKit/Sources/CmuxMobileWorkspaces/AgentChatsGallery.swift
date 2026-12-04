#if DEBUG && os(iOS)
import CmuxMobileModel
import SwiftUI

/// The Chats list (``AgentChatsList``, the screen's own `List`) on fixed chats, for screenshots and
/// UI tests of every state (`-cmux-mobile-paged-screen agentchats:SCENARIO`). Scenarios: `pages`
/// (three pages of 20 chats, 0.6 s each, then the end; Show Older Chats reads the next), `edgefail`
/// (the second page fails once: an alert, and Show Older Chats reads it again), `slow` (6 s older
/// pages: Show Older Chats spins), `stall` (older pages never answer: the spinner stays while a test
/// looks at it), `empty`, `firstfail` (no chats: the screen's failure),
/// `dupes` (the first page sends one chat twice), `emptythenone` (empty until a pull to refresh reads one chat),
/// `live` (CHATS-LIVE: the toolbar's Work button has `chat-0` start working, then need you, and its New
/// button starts a chat on the Mac, each told to the open list as acpmux tells a phone), `reread` (the
/// first page lands, then is read again over the kept rows, as a reopened screen does; the second
/// read takes 30 s, so a test sees the list while it rereads).
public struct AgentChatsGallery: View {
    @State private var model: AgentChatsModel
    /// Held here: the model keeps its backend weakly, as the app's workspace source owns the real one.
    @State private var backend: GalleryChatsBackend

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
                    AgentChatsList(model: model, macName: "Studio Mac", openHere: { _ in nil }, openNew: { _ in nil })
                case .loading:
                    ProgressView()
                case .failed(let message):
                    ContentUnavailableView("Couldn't load chats", systemImage: "exclamationmark.triangle", description: Text(message))
                        .accessibilityIdentifier("agentChats.failed")
                }
            }
            .alert("Couldn't do that", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.failure ?? "")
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
        .task {
            await model.load()
            guard backend.scenario == "reread" else { return }
            // motion: not an animation; a reopened screen reads its first page again a moment later.
            do { try await Task.sleep(for: .milliseconds(1_500)) } catch { return }
            await model.load()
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

    func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
        // motion: not an animation; the gallery's Mac answers after a network-like delay.
        if scenario == "reread", cursor == nil {
            firstReads += 1
            // motion: not an animation; the reread is slow, so it can be looked at.
            if firstReads > 1 { try await Task.sleep(for: .seconds(30)) }
        }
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
        let count = scenario == "emptythenone" ? 1 : 20
        var chats = (start..<(start + count)).map { n in
            AgentChatListing(id: "chat-\(n)", title: "\(titles[n % titles.count]) \(n)", harness: harnesses[n % harnesses.count],
                             cwd: "/Users/aziz/Development/cmux/worktrees/task-\(n % 7)", status: statuses[n % statuses.count],
                             updatedAt: Date(timeIntervalSinceReferenceDate: 815_000_000 - Double(n) * 3_600), archived: false)
        }
        if scenario == "dupes", start == 0 { chats.insert(chats[3], at: 7) }
        if scenario == "live" {
            chats = chats.map { chat in told.last { $0.id == chat.id }.map(chat.applying) ?? chat }
            if start == 0 { chats = started + chats }
        }
        let end = start + count
        return AgentChatPage(chats: chats, nextCursor: end < 60 && count == 20 ? String(end) : nil)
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
