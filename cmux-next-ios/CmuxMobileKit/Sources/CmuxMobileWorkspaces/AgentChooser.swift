#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// New Agent Chat With…: the Mac's agents and their models, as the Mac's model
/// picker lists them (sections "Harness" and "Model"; an agent the Mac can't run now
/// is "Unavailable" with the Mac's reason). Start Chat opens the chat on the Mac.
struct AgentChooser: View {
    /// The one symbol an agent picker error shows ("Couldn't load the agents"; Aziz, I37: "keep one
    /// icon for all picker errors"). It was New Task's too, until New Task left (2026-12-07).
    static let errorSymbol = "exclamationmark.triangle"

    let load: @MainActor () async throws -> AgentCatalog
    let start: @MainActor (AgentChatStart) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var phase: Phase = .loading
    @State private var harnessID: String?
    @State private var modelID: String?

    enum Phase {
        case loading
        case loaded(AgentCatalog)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(String(localized: "New Agent Chat", bundle: .module))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "Cancel", bundle: .module)) { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(String(localized: "Start Chat", bundle: .module)) { startChat() }
                            .disabled(selection == nil)
                            .accessibilityIdentifier("agentChooser.start")
                    }
                }
        }
        .task { await reload() }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            // The plain spinner at the system's full-page size, no words beside it (Aziz, I37:
            // "the spinner is too close to the text, just use a normal native spinner"). The shared
            // spinner turns at every cmux spinner's speed (NoSystemSpinnerTests); VoiceOver says what loads.
            // placeholder-ok: the chooser reads this Mac's agents as it opens; nothing kept can stand in.
            CmuxSpinner().controlSize(.large).accessibilityLabel(Text("Loading agents", bundle: .module))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("agentChooser.loading")
        case .failed(let message):
            ContentUnavailableView {
                Label(String(localized: "Couldn't load the agents", bundle: .module), systemImage: AgentChooser.errorSymbol)
            } description: {
                Text(message)
            } actions: {
                Button(String(localized: "Check again", bundle: .module)) { Task { await reload() } }
            }
        case .loaded(let catalog):
            List {
                Section(String(localized: "Harness", bundle: .module)) {
                    ForEach(catalog.harnesses) { harness in
                        harnessRow(harness)
                    }
                }
                if let harness = selectedHarness(in: catalog), !harness.models.isEmpty {
                    Section(String(localized: "Model", bundle: .module)) {
                        modelRow(id: nil, name: harness.offeredDefaultModel.map { "Default (\(modelName($0, in: harness)))" } ?? "Default",
                                 reason: nil)
                        ForEach(harness.models.filter { $0.id != "default" }) { model in
                            modelRow(id: model.id, name: model.name, reason: model.unavailableReason)
                        }
                    }
                }
            }
        }
    }

    private func harnessRow(_ harness: AgentHarnessChoice) -> some View {
        Button {
            guard harness.canStart else { return }
            harnessID = harness.id
            modelID = nil
        } label: {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(harness.name).foregroundStyle(harness.canStart ? theme.colors.label.color : theme.colors.label2.color)
                    if let reason = harness.unavailableReason {
                        Text(reason).font(theme.type.meta).foregroundStyle(theme.colors.label2.color)
                    }
                }
                Spacer()
                Text(harness.canStart ? (harness.isDefault ? String(localized: "Default", bundle: .module) : String(localized: "Ready", bundle: .module)) : String(localized: "Unavailable", bundle: .module))
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.label2.color)
                if harness.id == harnessID {
                    Image(systemName: "checkmark").fontWeight(.semibold)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.cmuxPressFill)
        .disabled(!harness.canStart)
        .accessibilityIdentifier("agentChooser.harness.\(harness.id)")
    }

    private func modelRow(id: String?, name: String, reason: String?) -> some View {
        Button {
            guard reason == nil else { return }
            modelID = id
        } label: {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).foregroundStyle(reason == nil ? theme.colors.label.color : theme.colors.label2.color)
                    if let reason {
                        Text(reason).font(theme.type.meta).foregroundStyle(theme.colors.label2.color)
                    }
                }
                Spacer()
                if reason != nil {
                    Text("Unavailable", bundle: .module).font(theme.type.meta).foregroundStyle(theme.colors.label2.color)
                }
                if id == modelID {
                    Image(systemName: "checkmark").fontWeight(.semibold)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.cmuxPressFill)
        .disabled(reason != nil)
        .accessibilityIdentifier("agentChooser.model.\(id ?? "default")")
    }

    private func modelName(_ id: String, in harness: AgentHarnessChoice) -> String {
        harness.models.first { $0.id == id }?.name ?? id
    }

    private func selectedHarness(in catalog: AgentCatalog) -> AgentHarnessChoice? {
        harnessID.flatMap(catalog.harness) ?? catalog.defaultChoice
    }

    private var selection: AgentChatStart? {
        guard case .loaded(let catalog) = phase, let harness = selectedHarness(in: catalog) else { return nil }
        return AgentChatStart(harness: harness.id, model: modelID)
    }

    private func startChat() {
        guard let selection else { return }
        dismiss()
        start(selection)
    }

    private func reload() async {
        phase = .loading
        do {
            let catalog = try await load()
            harnessID = catalog.defaultChoice?.id
            modelID = nil
            phase = .loaded(catalog)
        } catch {
            phase = .failed(UserFacingError.message(error, fallback: String(localized: "mobile.error.loadAgents", defaultValue: "Couldn't load the agents. Try again.", bundle: .module)))
        }
    }
}
#endif
