#if os(iOS)
import CmuxAgentBrands
import CmuxMobileDesign
import struct CmuxMobileModel.AgentHarnessChoice
import struct CmuxMobileModel.AgentNewChatChoices
import CmuxMobileRealtime
import CmuxMobileSupport
import CmuxMobileTransport
import SwiftUI

/// What the composer's model and effort pickers show (`ChatPickerMenu`): the store's values they
/// list, none of which change per streamed token or with the chat's status.
struct ChatPickerModel: Equatable {
    var loading: Bool
    var currentModelID: String?
    var currentModelName: String?
    var models: [ACPModelInfo]
    var modes: [ACPMode]
    var currentModeID: String?
    /// The provider accounts this chat may run on, the one in force marked `active`.
    var accounts: [AgentAccountChoice]
    /// The chat's harness (the one its first message starts, before it started).
    var harness: String
    var harnessName: String
    /// The Mac's agents, the chat's own among them; nil: the picker lists the chat's models only.
    var agents: [AgentHarnessChoice]?
    /// The pickers on their own row (an accessibility text size): the model's name may take two lines.
    var ownRow: Bool
    /// An accessibility text size: the account row leaves out its subtitle. A value, as `dark` is.
    var largeText: Bool
    /// The brand mark's scale beside the model's name (``ComposerGlyphs/scale``).
    var markScale: CGFloat
    /// The effort chip right of the model, its levels with the model's default marked.
    var effort: ChatEffortMenu?
    /// Dark appearance: the logos are drawn for it. A value here, not the view's own environment
    /// read, so the view has no dynamic property and its `==` alone decides a rebuild.
    var dark: Bool

    @MainActor init(_ store: AgentChatStore, agentSwitch: ChatAgentSwitch?, ownRow: Bool, largeText: Bool, markScale: CGFloat, dark: Bool) {
        self.dark = dark
        loading = store.newChatPickerLoading
        currentModelID = store.currentModelID
        currentModelName = store.currentModelName
        models = store.models
        modes = store.modes
        accounts = store.accounts
        currentModeID = store.currentModeID
        harness = store.newChatHarness ?? store.summary.harness
        harnessName = store.newChatHarness.map { AgentSessionSummary.displayName(harness: $0) } ?? store.summary.harnessDisplayName
        agents = agentSwitch?.agents
        self.ownRow = ownRow
        self.largeText = largeText
        self.markScale = markScale
        effort = ChatEffortMenu(option: store.effortOption,
                                harness: store.harnessChoices.first { $0.id == harness },
                                model: store.currentModelID)
    }

    /// The model picker is there: a model or a mode to pick, or the Mac's list still loading.
    var hasModelPicker: Bool { loading || currentModelID != nil || !models.isEmpty || !modes.isEmpty || !accounts.isEmpty }
    var hasModel: Bool { currentModelName != nil || currentModelID != nil }
    var currentModeName: String? { modes.first { $0.id == currentModeID }?.name }
    var currentAccountName: String? { accounts.first(where: \.active)?.displayName }
    /// The chat's provider by its mark's family ("claude"), else its harness id.
    var family: String { AgentSenderIcon.family(harness) ?? harness }
}

/// What the pickers' rows do, in the composer: one instance for the composer's life (its
/// `@State`), its closures set again on each run (`MenuActions`).
@MainActor final class ChatPickerMenuActions {
    /// Another agent picked: its harness and the model (nil: its own start model).
    let pick = MenuActions<(harness: String, model: String?)>()
}

/// The composer's model and effort pickers, side by side. Equal to another for the same chat,
/// values and actions object, so the composer's runs (each letter typed, each turn's status) leave
/// an open menu as it is (cmux-next-ios/CLAUDE.md, "Menus that hold still"); it reads nothing
/// from the store, only `model`, and calls the store only for a pick.
///
/// The model menu: the model in force first, checked; then one row per provider, each opening its
/// models (Aziz, 2026-12-19: "have each provider be an arrow which opens into an additional menu
/// with model selection"), the chat's own provider with a check on its logo, older releases under
/// Older Models. No Mode, Fork Conversation… or New Chat With (Aziz, 2026-12-18: "this should just
/// be a simple list of all models").
struct ChatPickerMenu: View, Equatable {
    let store: AgentChatStore
    let model: ChatPickerModel
    /// The composer's one actions object (the same instance on every run).
    let actions: ChatPickerMenuActions

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.store === rhs.store && lhs.actions === rhs.actions && lhs.model == rhs.model
    }

    /// Model and effort, two pickers each with its own icon and words (Aziz, 2026-12-17: "make the
    /// model and effort buttons separate menu pickers"). On their own row at accessibility sizes,
    /// the effort chip goes under the model's when the two don't fit side by side.
    var body: some View {
        if model.ownRow {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: ComposerChip.spacing) { chips }
                VStack(alignment: .leading, spacing: 4) { chips }
            }
        } else {
            HStack(spacing: ComposerChip.spacing) { chips }
        }
    }

    @ViewBuilder private var chips: some View {
        if model.hasModelPicker { modelMenu }
        if !model.loading, let effort = model.effort { effortMenu(effort) }
    }

    private var modelMenu: some View {
        Menu {
            #if DEBUG
            let _ = MenuBuildProbe.built("chat.picker")
            #endif
            if let agents = model.agents, model.hasModel, !AgentPickerList(agents: agents, own: model.harness).isEmpty {
                currentModelRow
                ownProviderMenu
                otherAgentsSection(agents)
            } else {
                // No other agents to list: the chat's models are the menu itself.
                modelList
                if let agents = model.agents { otherAgentsSection(agents) }
            }
            // An agent with modes and no models: its modes are what the chip picks.
            if model.models.isEmpty, model.currentModelID == nil, !model.modes.isEmpty { modeList }
            if !model.accounts.isEmpty { Section { accountMenu } }
        } label: {
            modelLabel
                // Loading: the chip's own shape, its words a placeholder bar until the Mac answers.
                .redacted(reason: model.loading ? .placeholder : [])
                .modifier(ComposerChip(lineLimit: model.ownRow ? 2 : 1))
        }
        .padding(.vertical, -5)
        // Ahead of the effort chip: at large text sizes the model's name truncates first.
        .layoutPriority(1)
        // Source order (the model in force, the chat's provider, then the others), not the reversed
        // order of a menu opened near the bottom of the screen.
        .menuOrder(.fixed)
        // Nothing to open until the Mac answered.
        .disabled(model.loading)
        .accessibilityLabel(model.loading || model.hasModel ? "Model" : (model.modes.isEmpty && !model.accounts.isEmpty ? String(localized: "mobile.agentChat.account.label", defaultValue: "Account", bundle: .module) : "Mode"))
        .accessibilityValue(model.loading ? Text("Loading")
            : Text([model.currentModelName ?? model.currentModelID, model.currentAccountName, model.currentModeName]
                .compactMap { $0 }.joined(separator: ", ")))
        .accessibilityIdentifier("agentChat.composer.model")
    }

    /// The accounts this chat may run on, last in the menu: a pick moves the chat's next message to
    /// it (`AgentChatStore.setAccount`, which asks first in a started chat). One turned off or signed
    /// out is disabled and says why.
    private var accountMenu: some View {
        Menu {
            ForEach(model.accounts) { account in
                Toggle(isOn: Binding(
                    get: { account.active },
                    set: { if $0 { store.setAccount(account.id) } }
                )) {
                    Text(verbatim: account.available ? account.name : account.displayName)
                    if !account.enabled {
                        Text(String(localized: "mobile.agentChat.account.turnedOff", defaultValue: "Turned off", bundle: .module))
                    } else if !account.signedIn {
                        Text(String(localized: "mobile.agentChat.account.signedOut", defaultValue: "Signed out", bundle: .module))
                    }
                    else if let email = account.email, account.displayName != account.name {
                        Text(verbatim: email)
                    }
                }
                .disabled(!account.available)
            }
        } label: {
            Text(String(localized: "mobile.agentChat.account.label", defaultValue: "Account", bundle: .module))
            // The submenu pins this header above its rows: at accessibility sizes a long address
            // would leave room for less than one account.
            if !model.largeText, let name = model.currentAccountName { Text(verbatim: name) }
        }
        .menuOrder(.fixed)
        .accessibilityIdentifier("agentChat.composer.account")
    }

    /// The model in force, first in the menu with the system's own checkmark and its provider under
    /// it: the selection reads at a glance when the menu opens (Aziz, 2026-12-21: the badge on the
    /// provider's logo alone did not say clearly enough which model is selected).
    @ViewBuilder private var currentModelRow: some View {
        if let name = model.currentModelName ?? model.currentModelID {
            Section {
                Toggle(isOn: .constant(true)) {
                    Text(name)
                    Text(AgentPickerList.title(family: model.family) ?? model.harnessName)
                }
                .accessibilityIdentifier("agentChat.composer.model.current")
            }
        }
    }

    /// The chat's own provider: its logo with a check (a submenu row has no checkmark of its own
    /// on iOS), the model in force under its name, and its models inside, that one checked.
    private var ownProviderMenu: some View {
        // Named as the row it is when another chat's agent ("Claude Code", not "Claude").
        let title = AgentPickerList.title(family: model.family) ?? model.harnessName
        return Menu {
            modelRows
            ownOlderModels
        } label: {
            Label {
                Text(title)
                if let name = model.currentModelName ?? model.currentModelID { Text(name) }
            } icon: {
                if let mark = AgentPickerList.mark(model.family, dark: model.dark, checked: true) {
                    mark
                } else {
                    Image(systemName: "checkmark")
                }
            }
        }
        .menuOrder(.fixed)
        .accessibilityLabel(Text("\(title), selected"))
        .accessibilityIdentifier("agentChat.composer.provider.own")
    }

    /// The chat's agent's older releases from the Mac's catalog, not already among its models: a
    /// submenu at the end of its models, the one in force checked.
    @ViewBuilder private var ownOlderModels: some View {
        if let agent = model.agents?.first(where: { $0.id == model.harness }) {
            let older = AgentNewChatChoices.olderModels(of: agent).filter { choice in !model.models.contains { $0.id == choice.id } }
            if !older.isEmpty {
                Section {
                    Menu("Older Models") {
                        ForEach(older) { choice in
                            checkButton(choice.displayName, checked: choice.id == model.currentModelID) { store.setModel(choice.id) }
                        }
                    }
                    .menuOrder(.fixed)
                    .accessibilityIdentifier("agentChat.composer.olderModels")
                }
            }
        }
    }

    /// The model chip as the Mac's model chip draws it: the harness's mark and the model. A mode
    /// other than the agent's first (Plan, Full access) is a small symbol, not its name (issue
    /// 51331: "Opus 5.5 Bypass permissions Medium" read as one long run of words).
    private var modelLabel: some View {
        HStack(spacing: 6) {
            if let family = AgentSenderIcon.family(model.harness), AgentBrandCatalog.spec(forAgent: family) != nil {
                AgentBrandMark(agent: family, size: (16 * model.markScale).rounded(), style: .brand)
                    .accessibilityHidden(true)
            }
            Text(model.currentModelName ?? model.currentModelID ?? model.currentModeName ?? model.currentAccountName ?? "Model")
            if model.hasModel, let mode = model.currentModeID, mode != model.modes.first?.id, model.currentModeName != nil {
                Image(systemName: ACPMode.pillSymbol(mode))
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(ACPMode.isFullAccess(mode) ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
            }
        }
    }

    /// The effort picker: its own chip, the agent's levels checkable in one list, the model's own
    /// level marked "(Default)" when the Mac's catalog names it.
    private func effortMenu(_ effort: ChatEffortMenu) -> some View {
        let title = effort.title ?? String(localized: "mobile.agentChat.composer.effort", defaultValue: "Effort", bundle: .module)
        return Menu {
            #if DEBUG
            let _ = MenuBuildProbe.built("chat.effort")
            #endif
            // The agent may call it "Reasoning"; it is always Effort here.
            Section(String(localized: "mobile.agentChat.composer.effort", defaultValue: "Effort", bundle: .module)) {
                ForEach(effort.levels) { level in
                    checkButton(level.isDefault
                                ? String(localized: "mobile.agentChat.composer.effortDefault", defaultValue: "\(level.name) (Default)", bundle: .module)
                                : level.name,
                                checked: level.value == effort.current) {
                        store.setConfig(effort.optionID, value: level.value)
                    }
                }
            }
        } label: {
            // The level alone, in a quieter ink than the model, as the inline composer's effort.
            Text(title)
                .foregroundStyle(CmuxMobileTheme.standard.colors.label3.color)
                .modifier(ComposerChip(lineLimit: 1))
        }
        .padding(.vertical, -5)
        // Never squeezed: the model's name truncates first.
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(2)
        .menuOrder(.fixed)
        // As the inline composer's effort chip reads ("Effort, High").
        .accessibilityLabel(String(localized: "mobile.agentChat.composer.effortLabel", defaultValue: "Effort, \(title)", bundle: .module))
        .accessibilityIdentifier("agentChat.composer.effort")
    }

    /// The chat's models, the one in force checked. With no list (only a current model reported),
    /// that model alone, as a row that does nothing.
    @ViewBuilder private var modelList: some View {
        if model.models.isEmpty {
            if let name = model.currentModelName ?? model.currentModelID {
                Button {} label: { Text(name) }
                    .disabled(true)
            }
        } else {
            Section(model.harnessName) { modelRows }
        }
    }

    /// One checkable row per model of the chat. Toggles rather than an inline picker: an inline
    /// picker inside a menu section drops the section's header.
    @ViewBuilder private var modelRows: some View {
        if model.models.isEmpty, let name = model.currentModelName ?? model.currentModelID {
            checkButton(name, checked: true) {}
        }
        ForEach(model.models) { choice in
            checkButton(choice.name, checked: choice.id == model.currentModelID) { store.setModel(choice.id) }
                .accessibilityIdentifier("agentChat.composer.model.\(choice.id)")
        }
    }

    /// The Mac's agents other than the chat's, in its order, as its own picker lists every harness
    /// (`ComposerPickers.tsx`): each a submenu of its models. One the Mac can't run now (its
    /// launcher's `unavailable`) shows disabled with the Mac's reason. Before the first message a
    /// pick makes it the chat's agent; in a started chat it opens a new chat on that agent, as the
    /// Mac's `chat.new {harness}` (a session keeps its agent).
    @ViewBuilder private func otherAgentsSection(_ agents: [AgentHarnessChoice]) -> some View {
        let list = AgentPickerList(agents: agents, own: model.harness)
        ForEach(list.main) { row in otherAgentRow(row) }
        if !list.more.isEmpty {
            Section {
                Menu {
                    ForEach(list.more) { row in otherAgentRow(row) }
                } label: {
                    Label("More Agents", systemImage: "ellipsis.circle")
                }
                .menuOrder(.fixed)
                .accessibilityIdentifier("agentChat.composer.agent.more")
            }
        }
    }

    /// One agent: its mark and plain name. With models it opens them; one the Mac can't start now
    /// is disabled, its row naming the Mac's reason.
    @ViewBuilder private func otherAgentRow(_ row: AgentPickerList.Row) -> some View {
        let agent = row.agent
        let models = AgentNewChatChoices.models(of: agent)
        let mark = AgentPickerList.mark(agent.family.isEmpty ? agent.id : agent.family, dark: model.dark)
        if let reason = agent.unavailableReason {
            // The Mac's words for why its launcher can't run now (acpmux `unavailable`): two texts,
            // no icon, so iOS draws the reason as the row's subtitle.
            Button {} label: {
                Text(row.title)
                Text(reason)
            }
            .disabled(true)
            .accessibilityIdentifier("agentChat.composer.agent.\(agent.id)")
        } else if models.isEmpty {
            Button { actions.pick((agent.id, nil)) } label: { agentLabel(row.title, mark) }
                .accessibilityIdentifier("agentChat.composer.agent.\(agent.id)")
        } else {
            Menu {
                ForEach(models) { choice in
                    Button(choice.displayName) { actions.pick((agent.id, choice.id)) }
                }
                let older = AgentNewChatChoices.olderModels(of: agent).filter { choice in !models.contains { $0.id == choice.id } }
                if !older.isEmpty {
                    Section {
                        Menu("Older Models") {
                            ForEach(older) { choice in
                                Button(choice.displayName) { actions.pick((agent.id, choice.id)) }
                            }
                        }
                        .menuOrder(.fixed)
                    }
                }
            } label: {
                agentLabel(row.title, mark)
            }
            .menuOrder(.fixed)
            .accessibilityIdentifier("agentChat.composer.agent.\(agent.id)")
        }
    }

    @ViewBuilder private func agentLabel(_ title: String, _ mark: Image?) -> some View {
        if let mark {
            Label { Text(title) } icon: { mark }
        } else {
            Label(title, systemImage: "terminal")
        }
    }

    /// ACP `session/set_mode` over the link, for an agent whose only setting is its mode.
    private var modeList: some View {
        Section("Mode") {
            ForEach(model.modes) { mode in
                checkButton(mode.name, checked: mode.id == model.currentModeID) { store.setMode(mode.id) }
            }
        }
    }

    /// A menu row checked when it is the value in force. A Toggle, not a Button with a checkmark
    /// image: iOS draws a menu Toggle's own checkmark at every text size, while it drops a row's
    /// image at accessibility sizes. Choosing the checked row again changes nothing.
    private func checkButton(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { checked }, set: { on in if on { action() } }))
    }
}
#endif
