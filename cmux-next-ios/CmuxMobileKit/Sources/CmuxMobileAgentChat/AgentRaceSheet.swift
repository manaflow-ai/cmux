#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// The native companion to the Mac's race panel. All outcomes come from acpmux.
struct AgentRaceSheet: View {
    let store: AgentChatStore
    let actions: AgentChatTabActions?
    @State private var model: AgentRaceStore
    @State private var prompt = ""
    @State private var selected: Set<AgentRaceTarget> = []
    @State private var reviewer: AgentRaceTarget?
    @State private var path: [String] = []
    @Environment(\.dismiss) private var dismiss

    init(store: AgentChatStore, actions: AgentChatTabActions?) {
        self.store = store
        self.actions = actions
        _model = State(initialValue: AgentRaceStore(source: store.source))
    }

    private struct Choice: Identifiable {
        let target: AgentRaceTarget
        let label: String
        var id: AgentRaceTarget { target }
    }

    private var choices: [Choice] {
        store.harnessChoices.filter { $0.unavailableReason == nil }.flatMap { harness in
            harness.models.filter { $0.unavailableReason == nil }.map { model in
                Choice(target: AgentRaceTarget(harness: harness.id, model: model.id),
                       label: "\(harness.name) · \(model.displayName)")
            }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section(RaceText.task) {
                    TextEditor(text: $prompt)
                        .frame(minHeight: 120)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityLabel(RaceText.task)
                        .accessibilityIdentifier("chat.race.prompt")
                }
                Section(RaceText.models) {
                    if choices.isEmpty { Text(RaceText.unavailable).foregroundStyle(.secondary) }
                    ForEach(choices) { choice in
                        Toggle(choice.label, isOn: Binding(get: { selected.contains(choice.target) }, set: { on in
                            if on { selected.insert(choice.target) } else { selected.remove(choice.target) }
                        }))
                    }
                }
                Section(RaceText.reviewer) {
                    Picker(RaceText.reviewer, selection: $reviewer) {
                        Text(RaceText.reviewer).tag(Optional<AgentRaceTarget>.none)
                        ForEach(choices) { choice in Text(choice.label).tag(Optional(choice.target)) }
                    }
                }
                Section {
                    Button(RaceText.start, systemImage: "flag.checkered") {
                        guard let reviewer else { return }
                        let targets = choices.filter { selected.contains($0.target) }.map(\.target)
                        Task {
                            if let id = await model.start(prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                                                          candidates: targets, reviewer: reviewer) { path.append(id) }
                        }
                    }
                    .disabled(model.busy || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              selected.count < 2 || reviewer == nil || !choices.contains(where: { $0.target == reviewer }) || selected.contains(where: { target in !choices.contains { $0.target == target } }))
                    .accessibilityIdentifier("chat.race.start")
                }
                errorSection
                Section(RaceText.recent) {
                    if model.loading { Text(RaceText.pending).foregroundStyle(.secondary) }
                    else if model.races.isEmpty { Text(RaceText.empty).foregroundStyle(.secondary) }
                    ForEach(model.races) { race in
                        NavigationLink(value: race.id) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(race.prompt).lineLimit(2)
                                Text(RaceText.state(race.state)).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle(RaceText.title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { id in
                if let race = model.races.first(where: { $0.id == id }) { details(race) }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(role: .close) { dismiss() } } }
        }
        .task { await model.observe() }
        .task { await storeSurfaceAgents() }
    }

    @ViewBuilder private var errorSection: some View {
        if let error = model.error {
            Section {
                Text(error).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func details(_ race: AgentModelRace) -> some View {
        Form {
            Section {
                Text(race.prompt).textSelection(.enabled)
                Text(RaceText.state(race.state)).foregroundStyle(.secondary)
                if let reason = race.reason, !reason.isEmpty { Text(reason).textSelection(.enabled) }
                if let winner = race.winner, let session = winner.sessionId, let open = actions?.openSession {
                    Button(RaceText.winner, systemImage: "arrow.up.forward") {
                        dismiss()
                        Task { await open(session, winner.target.harness, race.prompt) }
                    }
                    .accessibilityIdentifier("chat.race.winner")
                }
            }
            errorSection
            ForEach(race.candidates) { candidate in
                Section(candidate.target.model ?? candidate.target.harness) {
                    Text(RaceText.state(candidate.state)).font(.footnote).foregroundStyle(.secondary)
                    if let reply = candidate.reply, !reply.isEmpty { Text(reply).textSelection(.enabled) }
                    if let error = candidate.error, !error.isEmpty { Text(error).textSelection(.enabled) }
                    if let session = candidate.sessionId, let open = actions?.openSession {
                        Button(RaceText.open, systemImage: "arrow.up.forward") {
                            dismiss()
                            Task { await open(session, candidate.target.harness, race.prompt) }
                        }
                        .accessibilityIdentifier("chat.race.candidate.\(candidate.id)")
                    }
                }
            }
            if race.canCancel {
                Section {
                    Button(race.needsCleanupRetry ? RaceText.retry : RaceText.cancel,
                           systemImage: race.needsCleanupRetry ? "arrow.clockwise" : "stop.circle",
                           role: .destructive) {
                        Task { await model.cancel(race.id) }
                    }
                    .disabled(model.busy)
                    .accessibilityIdentifier("chat.race.cancel")
                }
            }
        }
        .navigationTitle(RaceText.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button(role: .close) { dismiss() } } }
    }

    private func storeSurfaceAgents() async {
        guard let agents = actions?.agents else { return }
        for await list in agents() where !list.isEmpty { store.harnessChoices = list }
    }
}

private enum RaceText {
    static let title = String(localized: "race.title", defaultValue: "Model race", bundle: .module)
    static let task = String(localized: "race.task", defaultValue: "Task", bundle: .module)
    static let models = String(localized: "race.models", defaultValue: "Models", bundle: .module)
    static let reviewer = String(localized: "race.reviewer", defaultValue: "Reviewer", bundle: .module)
    static let start = String(localized: "race.start", defaultValue: "Start race", bundle: .module)
    static let recent = String(localized: "race.recent", defaultValue: "Recent races", bundle: .module)
    static let empty = String(localized: "race.empty", defaultValue: "Choose at least two models and a reviewer.", bundle: .module)
    static let pending = String(localized: "race.pending", defaultValue: "Pending", bundle: .module)
    static let open = String(localized: "mobile.race.openCandidate", defaultValue: "Open chat", bundle: .module)
    static let winner = String(localized: "mobile.race.openWinner", defaultValue: "Open winning chat", bundle: .module)
    static let cancel = String(localized: "race.cancel", defaultValue: "Cancel race", bundle: .module)
    // retry-prompt-ok: Retrying cleanup can stop retained child sessions.
    static let retry = String(localized: "mobile.race.retry", defaultValue: "Retry", bundle: .module)
    static let unavailable = String(localized: "mobile.race.unavailable", defaultValue: "Model races are unavailable for this chat.", bundle: .module)

    static func state(_ state: String) -> String {
        switch state {
        case "pending": pending
        case "running": String(localized: "race.running", defaultValue: "Running", bundle: .module)
        case "reviewing": String(localized: "race.reviewing", defaultValue: "Reviewing", bundle: .module)
        case "completed": String(localized: "race.completed", defaultValue: "Completed", bundle: .module)
        case "failed": String(localized: "race.failed", defaultValue: "Failed", bundle: .module)
        case "cancelled": String(localized: "race.cancelled", defaultValue: "Cancelled", bundle: .module)
        case "discarded": String(localized: "race.discarded", defaultValue: "Discarded", bundle: .module)
        default: state
        }
    }
}
#endif
