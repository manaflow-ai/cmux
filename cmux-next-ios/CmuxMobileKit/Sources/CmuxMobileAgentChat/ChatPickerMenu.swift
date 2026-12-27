#if os(iOS)
import CmuxAgentBrands
import CmuxMobileDesign
import struct CmuxMobileModel.AgentHarnessChoice
import struct CmuxMobileModel.AgentModelChoice
import struct CmuxMobileModel.AgentNewChatChoices
import CmuxMobileRealtime
import CmuxMobileSupport
import CmuxMobileTransport
import SwiftUI
import UIKit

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
    /// The pick the chat's next message takes: the chips show it, and the menu checks it.
    var held: HeldAgentPick?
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

    @MainActor init(_ store: AgentChatStore, agentSwitch: ChatAgentSwitch?, ownRow: Bool, largeText: Bool = false, markScale: CGFloat, dark: Bool) {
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
        held = agentSwitch?.held
        self.ownRow = ownRow
        self.largeText = largeText
        self.markScale = markScale
        effort = if let held {
            ChatEffortMenu(held: held)
        } else {
            ChatEffortMenu(option: store.effortOption,
                           harness: store.harnessChoices.first { $0.id == harness },
                           model: store.currentModelID)
        }
    }

    /// The model picker is there: a model or a mode to pick, or the Mac's list still loading.
    var hasModelPicker: Bool { loading || currentModelID != nil || !models.isEmpty || !modes.isEmpty || !accounts.isEmpty }
    var hasModel: Bool { currentModelName != nil || currentModelID != nil }
    var currentModeName: String? { modes.first { $0.id == currentModeID }?.name }
    var currentAccountName: String? { accounts.first(where: \.active)?.displayName }
    /// The chat's provider by its mark's family ("claude"), else its harness id.
    var family: String { AgentSenderIcon.family(harness) ?? harness }
    /// What the chip names and the menu's first row checks: the held pick, else the model in force.
    var shownModelName: String? { held.map { $0.modelName ?? $0.agentName } ?? currentModelName ?? currentModelID }
}

/// What the pickers' rows do, in the composer: one instance for the composer's life (its
/// `@State`), its closures set again on each run (`MenuActions`).
@MainActor final class ChatPickerMenuActions {
    /// Another agent picked: its harness and the model (nil: its own start model).
    let pick = MenuActions<(harness: String, model: String?)>()
    /// One of the chat's own models picked, which drops a held pick.
    let own = MenuActions<String>()
    /// A level picked for the held pick.
    let heldEffort = MenuActions<String>()
}

/// The composer's model and effort pickers, side by side. Equal to another for the same chat,
/// values and actions object, so the composer's runs (each letter typed, each turn's status) leave
/// an open menu as it is (cmux-next-ios/CLAUDE.md, "Menus that hold still"); it reads nothing
/// from the store, only `model`, and calls the store only for a pick.
///
/// Each menu is a UIKit one built as it opens (`StillMenuButton`): a value the pickers do show also
/// changes while a menu is open (the Mac's agents read again, a mode the agent switched), and SwiftUI's
/// `Menu` then replaced the open menu's rows and jumped back to the first one (issue 89369). The chips
/// follow such a change at once; the open menu lists what it opened with.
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
        modelLabel
            // Loading: the chip's own shape, its words a placeholder bar until the Mac answers.
            .redacted(reason: model.loading ? .placeholder : [])
            .modifier(ComposerChip(lineLimit: model.ownRow ? 2 : 1))
            .accessibilityHidden(true)
            .overlay {
                StillMenuButton(
                    label: model.loading || model.hasModel ? String(localized: "Model")
                        : (model.modes.isEmpty && !model.accounts.isEmpty
                            ? String(localized: "mobile.agentChat.account.label", defaultValue: "Account", bundle: .module)
                            : String(localized: "Mode")),
                    value: model.loading ? String(localized: "Loading")
                        : [model.shownModelName, model.currentAccountName, model.held.map(Self.nextMessage) ?? model.currentModeName]
                            .compactMap { $0 }.joined(separator: ", "),
                    identifier: "agentChat.composer.model") { modelUIMenu() }
            }
            // Nothing to open until the Mac answered.
            .disabled(model.loading)
            .padding(.vertical, -5)
            // Ahead of the effort chip: at large text sizes the model's name truncates first.
            .layoutPriority(1)
    }

    /// The model picker's rows as of now, in source order: the model in force, the chat's provider,
    /// then the others.
    func modelUIMenu() -> UIMenu {
        #if DEBUG
        MenuBuildProbe.built("chat.picker")
        #endif
        var rows: [UIMenuElement] = []
        if let agents = model.agents, model.hasModel, !AgentPickerList(agents: agents, own: model.harness).isEmpty {
            rows += currentModelRow
            rows.append(ownProviderMenu)
            rows += otherAgents(agents)
        } else {
            // No other agents to list: the chat's models are the menu itself.
            rows += modelList
            if let agents = model.agents { rows += otherAgents(agents) }
        }
        // An agent with modes and no models: its modes are what the chip picks.
        if model.models.isEmpty, model.currentModelID == nil, !model.modes.isEmpty { rows.append(modeList) }
        if !model.accounts.isEmpty { rows.append(section([accountUIMenu])) }
        return UIMenu(children: rows)
    }

    /// The accounts this chat may run on, last in the menu: a pick moves the chat's next message to
    /// it (`AgentChatStore.setAccount`, switching immediately). One turned off or signed out is
    /// disabled and says why.
    private var accountUIMenu: UIMenu {
        let items: [UIAction] = model.accounts.map { account in
            let subtitle: String? = if !account.enabled {
                String(localized: "mobile.agentChat.account.turnedOff", defaultValue: "Turned off", bundle: .module)
            } else if !account.signedIn {
                String(localized: "mobile.agentChat.account.signedOut", defaultValue: "Signed out", bundle: .module)
            } else if let email = account.email, account.displayName != account.name {
                email
            } else {
                nil
            }
            return UIAction(
                title: account.available ? account.name : account.displayName,
                subtitle: subtitle,
                attributes: account.available ? [] : [.disabled],
                state: account.active ? .on : .off
            ) { [store] _ in
                store.setAccount(account.id)
            }
        }
        let menu = UIMenu(
            title: String(localized: "mobile.agentChat.account.label", defaultValue: "Account", bundle: .module),
            subtitle: model.largeText ? nil : model.currentAccountName,
            children: items
        )
        menu.accessibilityIdentifier = "agentChat.composer.account"
        return menu
    }

    /// Where a held pick takes the chat, in words: the first row's subtitle and the chip's value.
    nonisolated static func nextMessage(_ held: HeldAgentPick) -> String {
        String(localized: "mobile.agentChat.composer.heldPick", defaultValue: "Your next message switches this chat to \(held.agentName)", bundle: .module)
    }

    /// The model in force (or the held pick, which the next message takes), first in the menu with the system's own checkmark and its provider under

    /// it: the selection reads at a glance when the menu opens (Aziz, 2026-12-21: the badge on the
    /// provider's logo alone did not say clearly enough which model is selected).
    private var currentModelRow: [UIMenuElement] {
        guard let name = model.shownModelName else { return [] }
        let subtitle = model.held.map(Self.nextMessage) ?? AgentPickerList.title(family: model.family) ?? model.harnessName
        let row = UIAction(title: name, subtitle: subtitle, state: .on) { _ in }
        row.accessibilityIdentifier = "agentChat.composer.model.current"
        return [section([row])]
    }

    /// The chat's own provider: its logo with a check (a submenu row has no checkmark of its own
    /// on iOS), the model in force under its name, and its models inside, that one checked.
    private var ownProviderMenu: UIMenu {
        // Named as the row it is when another chat's agent ("Claude Code", not "Claude").
        let title = AgentPickerList.title(family: model.family) ?? model.harnessName
        let menu = UIMenu(title: title, subtitle: model.currentModelName ?? model.currentModelID,
                          image: AgentPickerList.mark(model.family, dark: model.dark, checked: model.held == nil)
                              ?? UIImage(systemName: model.held == nil ? "checkmark" : "terminal"),
                          children: modelRows + ownOlderModels)
        if model.held == nil { menu.accessibilityLabel = String(localized: "\(title), selected") }
        menu.accessibilityIdentifier = "agentChat.composer.provider.own"
        return menu
    }

    /// The chat's agent's older releases from the Mac's catalog, not already among its models: a
    /// submenu at the end of its models, the one in force checked.
    private var ownOlderModels: [UIMenuElement] {
        guard let agent = model.agents?.first(where: { $0.id == model.harness }) else { return [] }
        let older = AgentNewChatChoices.olderModels(of: agent).filter { choice in !model.models.contains { $0.id == choice.id } }
        return olderModels(older.map { choice in
            checkRow(choice.displayName, checked: isInForce(choice.id)) { [actions] in actions.own(choice.id) }
        }, identifier: "agentChat.composer.olderModels")
    }

    /// One of the chat's own models the next message runs on: none while another agent's is held.
    private func isInForce(_ id: String) -> Bool { model.held == nil && id == model.currentModelID }

    private func olderModels(_ rows: [UIMenuElement], identifier: String? = nil) -> [UIMenuElement] {
        guard !rows.isEmpty else { return [] }
        let menu = UIMenu(title: String(localized: "Older Models"), children: rows)
        menu.accessibilityIdentifier = identifier
        return [section([menu])]
    }

    /// The model chip as the Mac's model chip draws it: the harness's mark and the model. A mode
    /// other than the agent's first (Plan, Full access) is a small symbol, not its name (issue
    /// 51331: "Opus 5.5 Bypass permissions Medium" read as one long run of words).
    private var modelLabel: some View {
        HStack(spacing: 6) {
            if let family = model.held?.family ?? AgentSenderIcon.family(model.harness), AgentBrandCatalog.spec(forAgent: family) != nil {
                AgentBrandMark(agent: family, size: (16 * model.markScale).rounded(), style: .brand)
                    .accessibilityHidden(true)
            }
            Text(model.shownModelName ?? model.currentModeName ?? model.currentAccountName ?? "Model")
            if model.held != nil {
                // The Mac's fork mark on a held pick: the chat goes there with the next message.
                Image(systemName: "arrow.triangle.branch")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else if model.hasModel, let mode = model.currentModeID, mode != model.modes.first?.id, model.currentModeName != nil {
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
        // The level alone, in a quieter ink than the model, as the inline composer's effort.
        return Text(title)
            .foregroundStyle(CmuxMobileTheme.standard.colors.label3.color)
            .modifier(ComposerChip(lineLimit: 1))
            .accessibilityHidden(true)
            .overlay {
                // As the inline composer's effort chip reads ("Effort, High").
                StillMenuButton(label: String(localized: "mobile.agentChat.composer.effortLabel", defaultValue: "Effort, \(title)", bundle: .module),
                                identifier: "agentChat.composer.effort") { effortUIMenu(effort) }
            }
            .padding(.vertical, -5)
            // Never squeezed: the model's name truncates first.
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(2)
    }

    func effortUIMenu(_ effort: ChatEffortMenu) -> UIMenu {
        #if DEBUG
        MenuBuildProbe.built("chat.effort")
        #endif
        // The agent may call it "Reasoning"; it is always Effort here.
        let title = String(localized: "mobile.agentChat.composer.effort", defaultValue: "Effort", bundle: .module)
        return UIMenu(children: [section(effort.levels.map { level in
            checkRow(level.isDefault
                     ? String(localized: "mobile.agentChat.composer.effortDefault", defaultValue: "\(level.name) (Default)", bundle: .module)
                     : level.name,
                     checked: level.value == effort.current) { [store, actions, held = model.held != nil] in
                if held { actions.heldEffort(level.value) } else { store.setConfig(effort.optionID, value: level.value) }
            }
        }, title: title)])
    }

    /// The chat's models, the one in force checked. With no list (only a current model reported),
    /// that model alone, as a row that does nothing.
    private var modelList: [UIMenuElement] {
        guard model.models.isEmpty else { return [section(modelRows, title: model.harnessName)] }
        guard let name = model.currentModelName ?? model.currentModelID else { return [] }
        return [UIAction(title: name, attributes: .disabled) { _ in }]
    }

    /// One checkable row per model of the chat.
    private var modelRows: [UIMenuElement] {
        if model.models.isEmpty, let name = model.currentModelName ?? model.currentModelID {
            return [checkRow(name, checked: model.held == nil) { [actions, id = model.currentModelID ?? name] in actions.own(id) }]
        }
        return model.models.map { choice in
            checkRow(choice.name, checked: isInForce(choice.id), identifier: "agentChat.composer.model.\(choice.id)") { [actions] in
                actions.own(choice.id)
            }
        }
    }

    /// The Mac's agents other than the chat's, in its order, as its own picker lists every harness
    /// (`ComposerPickers.tsx`): each a submenu of its models. One the Mac can't run now (its
    /// launcher's `unavailable`) shows disabled with the Mac's reason. Before the first message a
    /// pick makes it the chat's agent; in a started chat it is held for the next message, which forks
    /// the chat onto it in this tab, as the Mac's (a session keeps its agent).
    private func otherAgents(_ agents: [AgentHarnessChoice]) -> [UIMenuElement] {
        let list = AgentPickerList(agents: agents, own: model.harness)
        let main = list.main.map(otherAgentRow)
        guard !list.more.isEmpty else { return main }
        let more = UIMenu(title: String(localized: "More Agents"), image: UIImage(systemName: "ellipsis.circle"),
                          children: list.more.map(otherAgentRow))
        more.accessibilityIdentifier = "agentChat.composer.agent.more"
        return main + [section([more])]
    }

    /// One agent: its mark and plain name. With models it opens them; one the Mac can't start now
    /// is disabled, its row naming the Mac's reason.
    private func otherAgentRow(_ row: AgentPickerList.Row) -> UIMenuElement {
        let agent = row.agent
        let models = AgentNewChatChoices.models(of: agent)
        let isHeld = model.held?.agent.id == agent.id
        let mark = AgentPickerList.mark(agent.family.isEmpty ? agent.id : agent.family, dark: model.dark, checked: isHeld)
            ?? UIImage(systemName: isHeld ? "checkmark" : "terminal")
        let element: UIMenuElement
        if let reason = agent.unavailableReason {
            // The Mac's words for why its launcher can't run now (acpmux `unavailable`), under the name.
            element = UIAction(title: row.title, subtitle: reason, attributes: .disabled) { _ in }
        } else if models.isEmpty {
            element = UIAction(title: row.title, image: mark) { [actions] _ in actions.pick((agent.id, nil)) }
        } else {
            func pick(_ choice: AgentModelChoice) -> UIMenuElement {
                checkRow(choice.displayName, checked: isHeld && choice.id == model.held?.model) { [actions] in actions.pick((agent.id, choice.id)) }
            }
            let older = AgentNewChatChoices.olderModels(of: agent).filter { choice in !models.contains { $0.id == choice.id } }
            element = UIMenu(title: row.title, image: mark, children: models.map(pick) + olderModels(older.map(pick)))
        }
        element.accessibilityIdentifier = "agentChat.composer.agent.\(agent.id)"
        return element
    }

    /// ACP `session/set_mode` over the link, for an agent whose only setting is its mode.
    private var modeList: UIMenu {
        section(model.modes.map { mode in
            checkRow(mode.name, checked: mode.id == model.currentModeID) { [store] in store.setMode(mode.id) }
        }, title: String(localized: "Mode"))
    }

    /// Rows set apart by separators, under `title` when it has one.
    private func section(_ rows: [UIMenuElement], title: String = "") -> UIMenu {
        UIMenu(title: title, options: .displayInline, children: rows)
    }

    /// A menu row checked when it is the value in force. Choosing the checked row again changes nothing.
    private func checkRow(_ title: String, checked: Bool, identifier: String? = nil, action: @escaping @MainActor () -> Void) -> UIAction {
        let row = UIAction(title: title, state: checked ? .on : .off) { _ in if !checked { action() } }
        row.accessibilityIdentifier = identifier
        return row
    }
}
#endif
