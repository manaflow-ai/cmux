// DEBUG and Demo builds only: the gallery's fixtures are never compiled into Production.
#if DEBUG && os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

/// Every card, row and state the agent chat can draw, each on the real ``AgentChatScreen`` fed by a
/// fixed transcript (``AgentChatGalleryScenario``), for the chat audit (I35) and its UI test
/// (`AgentChatGalleryUITests`). Nothing here is a mockup: the store, the transcript, the composer
/// and the cards are the shipping ones; only the session is a fixture (``GallerySession``).
///
/// Open it with `-cmux-mobile-agent-chat-gallery [SCENARIO]` (no scenario: the index), or turn on
/// the `chat.gallery` developer switch (Settings > Developer > Switches) and relaunch.
/// `-cmux-mobile-gallery-appearance light|dark` pins the scheme.
public struct AgentChatGalleryRoot: View {
    public static let argument = "-cmux-mobile-agent-chat-gallery"
    public static let switchKey = DevSwitches.key("chat.gallery")
    /// A live chat's mapping of one raw acpmux record (CmuxMobileLive's `AcpmuxRecords`, set at
    /// launch by `AcpmuxGalleryRecords.install()`): a scenario's `records` go through it, so their
    /// frames show what a real chat draws for those records. Nil: such scenarios show nothing.
    @MainActor public static var recordMapper: ((JSONValue) -> [AgentSessionEvent])?

    /// The launch asks for the gallery (the argument, or the developer switch).
    public static var isRequested: Bool {
        ProcessInfo.processInfo.arguments.contains(argument) || UserDefaults.standard.string(forKey: switchKey) == "on"
    }

    let initial: String?
    let scheme: ColorScheme?
    @State private var path: [String] = []

    /// `records` turns acpmux record lines into chat events (the live decoder, which this module
    /// cannot see): with it, the gallery also replays the Mac's display-plan transcripts.
    public init(arguments: [String] = ProcessInfo.processInfo.arguments,
                records: (@MainActor @Sendable (String) -> [AgentSessionEvent])? = nil) {
        if let records { AgentChatGalleryFixtures.macPlanRecords = records }
        func value(after flag: String) -> String? {
            arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        }
        let scenario = value(after: Self.argument)
        initial = scenario.flatMap { $0.hasPrefix("-") ? nil : $0 }
        let look = value(after: "-cmux-mobile-gallery-appearance")
        scheme = look == "dark" ? .dark : look == "light" ? .light : nil
    }

    public var body: some View {
        Group {
            if let initial, let scenario = AgentChatGalleryScenario.named(initial) {
                // One scenario, as the UI test captures it: the chat is the whole screen.
                AgentChatGalleryHost(scenario: scenario)
            } else {
                #if targetEnvironment(simulator)
                if let page = initial, page.hasPrefix("board-") {
                    ComposerReviewPage(page: String(page.dropFirst(6)))
                } else {
                    galleryIndex
                }
                #else
                galleryIndex
                #endif
            }
        }
        .preferredColorScheme(scheme)
        .onAppear {
            // The gallery replaces the shell, which starts the stall watchdog: a UI test that asks
            // for it (`CMUX_MOBILE_STALL_WATCHDOG=1`) reads the main thread's stalls here too.
            if ProcessInfo.processInfo.environment["CMUX_MOBILE_STALL_WATCHDOG"] == "1" { MainStallWatchdog.start() }
        }
    }

    private var galleryIndex: some View {
        NavigationStack(path: $path) {
            index
                .navigationDestination(for: String.self) { id in
                    if let scenario = AgentChatGalleryScenario.named(id) { AgentChatGalleryHost(scenario: scenario, pushed: true) }
                }
        }
    }

    private var index: some View {
        List {
            // visible-only: a fixed DEBUG index of about a dozen groups and a hundred rows, in a List (lazy rows).
            ForEach(AgentChatGalleryScenario.groups, id: \.self) { group in
                Section(group) {
                    ForEach(AgentChatGalleryScenario.all.filter { $0.group == group }) { scenario in
                        NavigationLink(value: scenario.id) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: scenario.title)
                                Text(verbatim: scenario.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("chatGallery.row.\(scenario.id)")
                    }
                }
            }
        }
        .overlay(alignment: .topLeading) {
            // Every scenario id, for the UI test (it captures each in its own launch).
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityLabel(Text(verbatim: "Scenarios"))
                .accessibilityValue(Text(verbatim: AgentChatGalleryScenario.all.map(\.id).joined(separator: ",")))
                .accessibilityIdentifier("chatGallery.ids")
        }
        .navigationTitle(Text(verbatim: "Agent Chat Gallery"))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                // Leaves the gallery at the next launch (the switch is what opened it).
                Button {
                    UserDefaults.standard.removeObject(forKey: Self.switchKey)
                } label: {
                    Text(verbatim: "Turn Off")
                }
                .accessibilityIdentifier("chatGallery.turnOff")
            }
        }
    }
}

/// One scenario on the real chat screen: its store, its surface prepared as the scenario asks.
struct AgentChatGalleryHost: View {
    let scenario: AgentChatGalleryScenario
    var pushed = false
    @State private var store: AgentChatStore
    @State private var surface = AgentChatSurface()
    @State private var ready = false

    init(scenario: AgentChatGalleryScenario, pushed: Bool = false) {
        self.scenario = scenario
        self.pushed = pushed
        let session = GallerySession(scenario: scenario)
        // The quiet line shows at once (it waits 3.5 s in a real chat), so the capture holds it.
        _store = State(initialValue: AgentChatStore(source: session, quietStatus: QuietStatusGate(delay: .zero)))
    }

    var body: some View {
        Group {
            if pushed {
                AgentChatScreen(store: store, surface: surface)
            } else {
                NavigationStack { AgentChatScreen(store: store, surface: surface) }
            }
        }
        .overlay(alignment: .topLeading) {
            // The UI test waits for this marker: the replay landed and the surface is set.
            Color.clear.frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityLabel(Text(verbatim: ready ? "ready" : "loading"))
                .accessibilityIdentifier(ready ? "chatGallery.ready.\(scenario.id)" : "chatGallery.loading")
        }
        .task { await prepare() }
    }

    private func prepare() async {
        surface.text = scenario.draft ?? ""
        surface.attachments = scenario.attachments
        // The replay is one batch on the store's own task: wait for it to land.
        for _ in 0..<100 where store.turns.isEmpty && scenario.expectsTurns {
            try? await Task.sleep(for: .milliseconds(20))
        }
        open(scenario.open)
        if scenario.replyInstead { surface.replyInsteadOfPermission = true }
        scenario.after?(store)
        if scenario.focus { surface.composerFocused = true }
        try? await Task.sleep(for: .milliseconds(400))
        ready = true
    }

    /// Opens the rows the scenario shows open, by the transcript's disclosure keys.
    private func open(_ what: Set<GalleryOpen>) {
        guard !what.isEmpty else { return }
        for turn in store.turns {
            // A long prompt's Show more (`PromptFold`).
            if what.contains(.prompts) { surface.disclosures.set(PromptFold.key(rowID: "u-\(turn.id)"), true) }
            // A finished turn's work is under its "Worked for" folds: open them to show it.
            if what.contains(.worked) || what.contains(.tools) || what.contains(.groups) || what.contains(.diffs) {
                for key in MacTurnFold.keys(turn) { surface.disclosures.set(key, true) }
            }
            for row in turn.rows {
                switch row {
                case .thought where what.contains(.thoughts):
                    surface.disclosures.set("thought-\(row.id)", true)
                case .tool(let call) where what.contains(.tools):
                    surface.disclosures.set("tool-\(call.id)", true)
                case .toolGroup(let id, let calls) where what.contains(.groups):
                    surface.disclosures.set("group-\(id)", true)
                    if what.contains(.tools) { for call in calls { surface.disclosures.set("tool-\(call.id)", true) } }
                case .edit(let call) where what.contains(.diffs):
                    surface.disclosures.set("diff-\(call.id)", true)
                default:
                    break
                }
            }
        }
    }
}

enum GalleryOpen: Hashable {
    case thoughts, tools, groups, diffs
    /// Every long prompt's Show more.
    case prompts
    /// Every finished turn's "Worked for" fold.
    case worked
}

/// A step of a scenario's live part, played after its replay.
enum GalleryStep {
    case event(AgentSessionEvent)
    case wait(Int)
    /// `text` streamed in pieces of `chunk` characters, `every` ms apart.
    case stream(String, messageID: String, thought: Bool = false, chunk: Int = 5, every: Int = 40)
    /// One raw acpmux record, mapped as a live chat maps it (``AgentChatGalleryRoot/recordMapper``).
    case record(JSONValue)
}

/// A fixed session: replays the scenario's records as one batch, plays its live steps, and answers
/// the person's actions as a session would (a permission answer, a stop, a new prompt).
@MainActor
final class GallerySession: AgentSessionSource {
    let summary: AgentSessionSummary
    let loadsHistory: Bool
    let isStarting: Bool
    let isOffline: Bool
    private let scenario: AgentChatGalleryScenario
    private var continuation: AsyncStream<AgentSessionEvent>.Continuation?
    private var player: Task<Void, Never>?
    private var sent = 0

    init(scenario: AgentChatGalleryScenario) {
        self.scenario = scenario
        summary = scenario.summary
        loadsHistory = scenario.loadsHistory
        isStarting = scenario.isStarting
        isOffline = scenario.isOffline
    }

    isolated deinit { player?.cancel() }

    func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        let recorded = scenario.records.flatMap { AgentChatGalleryRoot.recordMapper?($0) ?? [] }
        continuation.yield(.batch(scenario.harness.setup(usage: scenario.usage)
            + Self.startingRecently(scenario.events + (scenario.load?() ?? []) + recorded, scenario.runningTurn)))
        if !scenario.live.isEmpty {
            let steps = scenario.live
            let delay = scenario.liveDelay
            player = Task { [weak self] in
                // The screen is up before the first live record.
                try? await Task.sleep(for: .milliseconds(delay))
                for step in steps {
                    guard let self, !Task.isCancelled else { return }
                    await self.play(step)
                }
            }
        }
        return stream
    }

    /// The running turn started 42 s ago, so its Working label reads a few seconds as a live one
    /// does; the fixed fixture date would read as hundreds of minutes. Finished turns keep their dates.
    static func startingRecently(_ events: [AgentSessionEvent], _ running: String?) -> [AgentSessionEvent] {
        guard let running else { return events }
        let start = Date().addingTimeInterval(-42)
        return events.map { event in
            switch event {
            case .turnStarted(let id, _) where id == running:
                .turnStarted(turnId: id, at: start)
            case .userMessage(let text, let promptId, let id, let attachments, _) where id == running:
                .userMessage(text: text, promptId: promptId, turnId: id, attachments: attachments, at: start)
            default:
                event
            }
        }
    }

    private func play(_ step: GalleryStep) async {
        switch step {
        case .event(let event):
            continuation?.yield(event)
        case .wait(let ms):
            try? await Task.sleep(for: .milliseconds(ms))
        case .record(let record):
            for event in AgentChatGalleryRoot.recordMapper?(record) ?? [] { continuation?.yield(event) }
        case .stream(let text, let id, let thought, let chunk, let every):
            var index = text.startIndex
            while index < text.endIndex, !Task.isCancelled {
                let end = text.index(index, offsetBy: chunk, limitedBy: text.endIndex) ?? text.endIndex
                let piece = String(text[index..<end])
                continuation?.yield(.update(thought ? .agentThoughtChunk(text: piece) : .agentMessageChunk(text: piece, messageId: id)))
                index = end
                try? await Task.sleep(for: .milliseconds(every))
            }
        }
    }

    func send(_ intent: AgentClientIntent) {
        switch intent {
        case .respondPermission(let id, let optionID):
            // `approving` holds the answer, so the bar keeps its "Sending…" state.
            guard !scenario.holdsAnswers else { return }
            continuation?.yield(.permissionDecision(permissionId: id, optionId: optionID))
        case .answerQuestion(let id, let answer):
            continuation?.yield(.questionAnswered(questionId: id, answer: answer))
        case .cancel:
            player?.cancel()
            if let turn = scenario.runningTurn {
                continuation?.yield(.turnResult(turnId: turn, status: .cancelled, errorText: nil, at: .now))
            }
        case .prompt(let text, let attachments, _, let promptID, _):
            sent += 1
            let turn = "gallery-sent-\(sent)"
            continuation?.yield(.batch([
                .userMessage(text: text, promptId: promptID, turnId: turn, attachments: attachments, at: .now),
                .turnStarted(turnId: turn, at: .now),
                .update(.agentMessageChunk(text: "This is the gallery: nothing runs your message.", messageId: "\(turn)-m")),
                .turnResult(turnId: turn, status: .completed, errorText: nil, at: .now),
            ]))
        case .setModel(let id):
            continuation?.yield(.modelsAvailable(scenario.harness.models, current: id))
        case .setMode(let id):
            continuation?.yield(.update(.currentMode(id)))
        case .removeQueued(let id), .sendQueuedNow(let id):
            continuation?.yield(.dequeued(promptId: id))
        case .resumeQueue:
            continuation?.yield(.queuePaused(false, reason: nil))
        case .answerElevation(let ask, _):
            continuation?.yield(.elevationDecision(id: ask.id))
        default:
            break
        }
    }
}

/// The agent a scenario's chat runs.
enum GalleryHarness {
    case claude, codex

    var id: String { self == .claude ? "claude" : "codex" }
    var name: String { self == .claude ? "Claude" : "Codex" }

    var models: [ACPModelInfo] {
        switch self {
        case .claude: [ACPModelInfo(id: "opus-5.5", name: "Opus 5.5"), ACPModelInfo(id: "sonnet-5.5", name: "Sonnet 5.5")]
        case .codex: [ACPModelInfo(id: "gpt-5.5-codex", name: "GPT-5.5 Codex"), ACPModelInfo(id: "gpt-5.5-mini", name: "GPT-5.5 mini")]
        }
    }

    /// What a real chat's attach sends first: models, modes, effort, commands and the context meter.
    func setup(usage: Int) -> [AgentSessionEvent] {
        let modes: [ACPMode] = switch self {
        case .claude: [ACPMode(id: "default", name: "Manual"), ACPMode(id: "acceptEdits", name: "Accept edits"), ACPMode(id: "plan", name: "Plan")]
        case .codex: [ACPMode(id: "read-only", name: "Read Only"), ACPMode(id: "auto", name: "Auto"), ACPMode(id: "full-access", name: "Full Access")]
        }
        return [
            .modelsAvailable(models, current: models[0].id),
            .modesAvailable(modes, current: modes[self == .claude ? 0 : 1].id),
            .update(.configOptions([ACPConfigOption(id: "effort", name: "Effort", category: "thought_level", currentValue: "medium", options: [
                .init(value: "low", name: "Low"), .init(value: "medium", name: "Medium"), .init(value: "high", name: "High"),
            ])])),
            .update(.availableCommands([
                ACPAvailableCommand(name: "review", description: "Review the current diff"),
                ACPAvailableCommand(name: "compact", description: "Summarize the conversation to free context"),
                ACPAvailableCommand(name: "init", description: "Create an instructions file for this project"),
                ACPAvailableCommand(name: "test", description: "Run the test suite", hint: "filter"),
            ])),
            .update(.usage(used: usage, size: self == .claude ? 200_000 : 272_000)),
        ]
    }
}

/// One state of the chat: a fixed transcript, what the surface shows, and what plays live.
struct AgentChatGalleryScenario: Identifiable {
    let id: String
    let group: String
    let title: String
    var harness: GalleryHarness = .claude
    var status: AgentSessionSummary.Status = .idle
    var events: [AgentSessionEvent] = []
    /// Records read when the scenario opens, after `events` (a large transcript is not read for the index).
    var load: (@MainActor () -> [AgentSessionEvent])?
    /// Raw acpmux records (`{seq, at, dir, kind, msg}`), after `events`, mapped as a live chat maps
    /// them (``AgentChatGalleryRoot/recordMapper``).
    var records: [JSONValue] = []
    var live: [GalleryStep] = []
    var liveDelay = 600
    var usage = 48_000
    var loadsHistory = false
    var isStarting = false
    var isOffline = false
    var draft: String?
    var attachments: [AgentAttachment] = []
    var focus = false
    var open: Set<GalleryOpen> = []
    var replyInstead = false
    /// Permission answers never come back (the allow stays "Sending…").
    var holdsAnswers = false
    /// The running turn a Stop ends.
    var runningTurn: String?
    var after: (@MainActor (AgentChatStore) -> Void)?

    var expectsTurns: Bool { (!events.isEmpty || load != nil || !records.isEmpty) && !loadsHistory }

    var summary: AgentSessionSummary {
        AgentSessionSummary(id: "gallery-\(id)", name: "Transport switch", harness: harness.id, agentName: harness.name,
                            cwd: "~/Development/cmux", workspaceTitle: "cmux", macName: "Studio Mac", branch: "feat/transport-switch",
                            status: status, macID: "gallery", accountID: "gallery")
    }

    @MainActor static func named(_ id: String) -> AgentChatGalleryScenario? { all.first { $0.id == id } }

    @MainActor static var groups: [String] {
        var seen: [String] = []
        for scenario in all where !seen.contains(scenario.group) { seen.append(scenario.group) }
        return seen
    }

    @MainActor static let all: [AgentChatGalleryScenario] = AgentChatGalleryFixtures.scenarios()
}

#if targetEnvironment(simulator)
/// Simulator review only. Present the shipping card at point widths larger
/// than the current phone. Capture all rows in one screen on a 13-inch iPad.
private struct ComposerReviewPage: View {
    let page: String

    var body: some View {
        VStack(spacing: 0) {
            if page.hasPrefix("width"), let width = Int(page.dropFirst(5)) {
                row("composer-collapsed", width, 112)
                row("composer-draft", width, 148)
                row("composer-plan-mode", width, 134)
                row("composer-codex", width, 134)
                row("composer-attachments", width, 208)
                row("context-full", width, 134)
                row("working", width, 112)
                row("queue-draft", width, 134)
            } else if page.hasPrefix("size"), let index = Int(page.dropFirst(4)) {
                let sizes: [DynamicTypeSize] = [.xSmall, .small, .medium, .large, .xLarge, .xxLarge, .xxxLarge,
                                                 .accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5]
                let size = sizes[index]
                row("composer-draft", 375, 488).dynamicTypeSize(size)
                row("composer-attachments", 375, 508).dynamicTypeSize(size)
                row("composer-collapsed", 375, 116).dynamicTypeSize(size)
            } else if page.hasPrefix("rtl"), let width = Int(page.dropFirst(3)) {
                row("composer-codex", width, 220, rtl: true)
                row("composer-codex", width, 590, rtl: true).dynamicTypeSize(.accessibility5)
            } else if page.hasPrefix("long"), let width = Int(page.dropFirst(4)) {
                row("composer-draft", width, 292, long: true)
                row("composer-draft", width, 292, long: true).dynamicTypeSize(.accessibility5)
            } else if page.hasPrefix("fold"), let width = Int(page.dropFirst(4)) {
                row("composer-codex", width, 318).dynamicTypeSize(.accessibility5)
                row("composer-attachments", width, 497).dynamicTypeSize(.accessibility5)
                row("composer-plan-mode", width, 390).dynamicTypeSize(.accessibility5)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
        .ignoresSafeArea()
    }

    private func makeStore(_ scene: AgentChatGalleryScenario) -> AgentChatStore {
        let store = AgentChatStore(source: GallerySession(scenario: scene))
        store.nextFrame = nil
        store.apply(.batch(scene.harness.setup(usage: scene.usage) + scene.events))
        return store
    }

    @ViewBuilder
    private func row(_ id: String, _ width: Int, _ height: CGFloat, rtl: Bool = false, long: Bool = false) -> some View {
        if let scene = AgentChatGalleryScenario.named(id) {
            let store = makeStore(scene)
            let message = long ? String(repeating: "Keep this line.\n", count: 12) : (rtl ? "راجع هذه التغييرات." : scene.draft ?? "")
            BottomStackColumn(room: long ? 240 : 720, spacing: 12) {
                ChatComposer(store: store, text: .constant(message), attachments: .constant(scene.attachments),
                             focus: .constant(false), collapsible: true)
                    .layoutValue(key: TakesStackRoom.self, value: true)
            }
            .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
            .frame(width: CGFloat(width), height: height)
        }
    }
}
#endif
#endif
