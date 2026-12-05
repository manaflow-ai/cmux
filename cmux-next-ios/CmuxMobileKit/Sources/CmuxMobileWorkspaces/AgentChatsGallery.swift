#if DEBUG && os(iOS)
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

/// The Chats list (``AgentChatsList``, the screen's own `List`) on fixed chats, for screenshots and
/// UI tests of every state (`-cmux-mobile-paged-screen agentchats:SCENARIO`). Scenarios: `pages`
/// (three pages of 20 chats, 0.6 s each, then the end; Show Older Chats reads the next), `edgefail`
/// (the second page fails once: an alert, and Show Older Chats reads it again), `slow` (6 s older
/// pages: Show Older Chats spins), `stall` (older pages never answer: the spinner stays while a test
/// looks at it), `empty`, `firstfail` (no chats: the screen's failure),
/// `dupes` (the first page sends one chat twice), `emptythenone` (empty until a pull to refresh reads one chat),
/// `live` (CHATS-LIVE: the toolbar's Work button has `chat-0` start working, then need you, and its New
/// button starts a chat on the Mac, each told to the open list as acpmux tells a phone), `instant` (the
/// first page answers at once: a pull to refresh still turns for `RefreshPacer.minimumVisible`).
/// CHATS-SEARCH, with the search field and the Chats/Archived scope: `search` (10,000 chats the Mac
/// searches itself, one 150 ms round trip; the oldest is "Kumquat ledger migration", chats 1, 2 and
/// 9000 are archived), `searchslow` (the same Mac, 4 s per search: the rows held that match, then the
/// Mac's), `searchoffline` (the Mac can't be reached for the search: nothing new for a blip, then
/// the list's "Reconnecting to your Mac…" line, and past 45 s "Showing chats from earlier"; never
/// "No Results"), `oldmac` (the same chats on a Mac whose acpmux cannot search: the list filters the
/// pages it reads, Show Older Chats reads more), `searchfail` (the Mac refuses the search: its words
/// and Try Again in place of the matches).
/// The list's status line over the rows held (``ListStatusRow``), with the search field as the app's
/// page has it and the first page of chats held from an earlier open: `refreshing` (the newest page
/// never answers: "Updating…"), `reconnecting` (the Mac can't be reached: "Reconnecting to your
/// Mac…", which stays), `offline` (the same Mac, on to "Showing chats from earlier" past the bound),
/// `offlinenone` (none held: the page's words for an unreachable Mac), `refreshfail` (the Mac refuses
/// the newest page: the alert over the rows held), `plain` (the newest page answers: no line). Their
/// clock runs 10 times as fast, so the bound (10 s, then 45 s) passes in seconds.
public struct AgentChatsGallery: View {
    @State private var model: AgentChatsModel
    /// Held here: the model keeps its backend weakly, as the app's workspace source owns the real one.
    @State private var backend: GalleryChatsBackend

    public init(scenario: String) {
        let backend = GalleryChatsBackend(scenario: scenario)
        _backend = State(initialValue: backend)
        let model = AgentChatsModel(macID: "gallery", backend: backend, memory: GalleryChatsBackend.held(for: scenario))
        if let clock = GalleryChatsBackend.clock(for: scenario) { model.now = clock }
        _model = State(initialValue: model)
    }

    /// The search and status scenarios show the search field, as the app's Agent Chats page does.
    private var searches: Bool { GalleryChatsBackend.searchScenarios.contains(backend.scenario) }
    private var statusSearch: Bool { GalleryChatsBackend.statusScenarios.contains(backend.scenario) }

    public var body: some View {
        @Bindable var model = model
        NavigationStack {
            Group {
                switch model.phase {
                case .loaded:
                    AgentChatsList(model: model, macName: "Studio Mac", openHere: { _ in nil }, openNew: { _ in nil })
                case .loading:
                    CmuxSpinner(.large, role: .page)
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
            .navigationTitle(model.scope == .archived ? "Archived Chats" : "Agent Chats")
            .navigationBarTitleDisplayMode(.inline)
            .modifier(GallerySearch(on: searches, model: model))
            .modifier(GalleryStatusSearch(on: statusSearch, query: $model.query))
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
            #if DEBUG
            if searches, let launch = AgentChatsDebugLaunch.current {
                model.scope = launch.scope
                for (index, step) in launch.steps.enumerated() {
                    if index > 0 { try? await Task.sleep(for: .milliseconds(120)) }
                    model.query = step
                }
            }
            #endif
            await model.load()
        }
        .task(id: model.searchAsk) { if searches { await model.searchOnMac() } }
    }
}

/// The search field and the Chats/Archived scope (`agentChats.gallery.scope`), as on the app's page.
private struct GallerySearch: ViewModifier {
    let on: Bool
    @Bindable var model: AgentChatsModel

    func body(content: Content) -> some View {
        if on {
            content
                .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Picker("Show", selection: $model.scope) {
                            ForEach(AgentChatScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("agentChats.gallery.scope")
                    }
                }
        } else {
            content
        }
    }
}

/// The search field of the app's Agent Chats page, on the status scenarios.
private struct GalleryStatusSearch: ViewModifier {
    let on: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        if on {
            content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
        } else {
            content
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

    static let searchScenarios: Set<String> = ["search", "searchslow", "searchoffline", "oldmac", "searchfail"]

    /// The search scenarios' Mac: 10,000 chats, newest first, one a minute; the oldest is the far match.
    @ObservationIgnored private lazy var many: [AgentChatListing] = (0..<10_000).reversed().map(Self.seeded)

    nonisolated private static let topics = ["refactor the parser", "fix the flaky test", "write release notes", "tune the cache",
                                 "review the API", "port the sidebar", "trim the bundle", "profile startup"]
    nonisolated private static let harnesses = ["claude", "codex", "claude", "gemini"]

    /// Chat `n` of the search scenarios' Mac (0 is the oldest).
    nonisolated private static func seeded(_ n: Int) -> AgentChatListing {
        let id = String(format: "seed-%05d", n)
        let title: String = n == 0 ? "Kumquat ledger migration" : "Seeded chat \(n): \(topics[n % topics.count])"
        let minutesAgo = Double(10_000 - n) * 60
        let updated = Date(timeIntervalSinceReferenceDate: 815_000_000 - minutesAgo)
        let status: String = n % 97 == 3 ? "running" : "idle"
        let archived = n == 1 || n == 2 || n == 9000
        return AgentChatListing(id: id, title: title, harness: harnesses[n % harnesses.count], cwd: "/Users/aziz/src/app\(n % 7)",
                                status: status, updatedAt: updated, archived: archived)
    }

    func searchesAgentChats(on macID: String) -> Bool { Self.searchScenarios.contains(scenario) && scenario != "oldmac" }

    func agentChats(on macID: String, matching search: AgentChatSearch, cursor: String?) async throws -> AgentChatPage {
        // motion: not an animation; one round trip to the gallery's Mac (a slow Mac's takes 4 s).
        try await Task.sleep(for: scenario == "searchslow" ? .seconds(4) : .milliseconds(150))
        if scenario == "searchoffline" { throw ConnectionInterrupted() }
        if scenario == "searchfail" { throw WorkspaceCreationError("Studio Mac couldn't search its chats.", isForPerson: true) }
        let rows = AgentChatListing.filter(many, scope: search.archived ? .archived : .chats, query: search.query)
        let start = cursor.flatMap(Int.init) ?? 0
        let end = min(rows.count, start + 100)
        return AgentChatPage(chats: Array(rows[start..<end]), nextCursor: end < rows.count ? String(end) : nil)
    }

    /// The scenarios of the list's status line over the rows held (the type's doc lists them).
    static let statusScenarios: Set<String> = ["refreshing", "reconnecting", "offline", "offlinenone", "refreshfail", "plain"]

    /// The first page of chats, as an earlier open of the list kept it, for the status scenarios that
    /// hold rows (the list shows them at once and reads the newest page again over them).
    static func held(for scenario: String) -> AgentChatsMemory? {
        guard statusScenarios.contains(scenario), scenario != "offlinenone" else { return nil }
        let memory = AgentChatsMemory()
        memory.keep(AgentChatPage(chats: page(start: 0, count: 20), nextCursor: "20"), for: "gallery")
        return memory
    }

    /// The status scenarios' clock: 10 times as fast from launch, so the list's patience (10 s
    /// quiet, 45 s to stale) passes in seconds; `reconnecting` stops at 30 s, short of stale.
    static func clock(for scenario: String) -> (@Sendable () -> ContinuousClock.Instant)? {
        guard statusScenarios.contains(scenario) else { return nil }
        let start = ContinuousClock.now
        let cap: Duration? = scenario == "reconnecting" ? .seconds(30) : nil
        return {
            let elapsed = (ContinuousClock.now - start) * 10
            return start + (cap.map { min(elapsed, $0) } ?? elapsed)
        }
    }

    struct Refused: LocalizedError {
        var errorDescription: String? { "The gallery's Mac couldn't list its chats." }
    }

    func canListAgentChats(on macID: String) -> Bool { true }

    func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
        // motion: not an animation; the gallery's Mac answers after a network-like delay.
        // `hold`: the first page never comes while a capture looks at the loading state; `instant`: it comes at once.
        try await Task.sleep(for: cursor == nil ? (scenario == "hold" ? .seconds(600) : scenario == "instant" ? .zero : .milliseconds(600))
                             : scenario == "stall" ? .seconds(600) : scenario == "slow" ? .seconds(6) : .milliseconds(600))
        if scenario == "firstfail" { throw Refused() }
        if Self.searchScenarios.contains(scenario) {
            let start = cursor.flatMap(Int.init) ?? 0
            let end = min(many.count, start + 100)
            return AgentChatPage(chats: Array(many[start..<end]), nextCursor: end < many.count ? String(end) : nil)
        }
        if Self.statusScenarios.contains(scenario), cursor == nil {
            switch scenario {
            case "refreshing": try await Task.sleep(for: .seconds(600))
            case "refreshfail": throw Refused()
            case "plain": break
            default: throw ConnectionInterrupted()
            }
        }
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
        let count = scenario == "emptythenone" ? 1 : 20
        var chats = Self.page(start: start, count: count)
        if scenario == "dupes", start == 0 { chats.insert(chats[3], at: 7) }
        if scenario == "live" {
            chats = chats.map { chat in told.last { $0.id == chat.id }.map(chat.applying) ?? chat }
            if start == 0 { chats = started + chats }
        }
        let end = start + count
        return AgentChatPage(chats: chats, nextCursor: end < 60 && count == 20 ? String(end) : nil)
    }

    /// Chats `start..<start + count` of the gallery's Mac, newest first.
    static func page(start: Int, count: Int) -> [AgentChatListing] {
        let harnesses = ["claude", "codex", "claude", "gemini"]
        let titles = ["Fix the paged list's anchor", "Ship iOS infinite scroll", "Review #45778", "Agent chats search",
                      "Workspace sidebar groups", "Dark mode pass", "Composer keyboard pin", "Feed pagination plan"]
        let statuses = ["idle", "running", "waiting", "idle", "idle"]
        return (start..<(start + count)).map { n in
            AgentChatListing(id: "chat-\(n)", title: "\(titles[n % titles.count]) \(n)", harness: harnesses[n % harnesses.count],
                             cwd: "/Users/aziz/Development/cmux/worktrees/task-\(n % 7)", status: statuses[n % statuses.count],
                             updatedAt: Date(timeIntervalSinceReferenceDate: 815_000_000 - Double(n) * 3_600), archived: false)
        }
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
