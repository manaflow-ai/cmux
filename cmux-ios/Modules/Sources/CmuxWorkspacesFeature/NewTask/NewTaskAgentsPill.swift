import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// The agents that run the task: a pill that names them, and a menu that picks them. A tap
/// toggles an agent and the menu stays open; several can be picked, each with its own settings,
/// and each one gets the task in its own workspace.
struct NewTaskAgentsPill: View {
    let model: NewTaskModel

    var body: some View {
        Menu {
            menu
        } label: {
            HStack(spacing: NewTaskSizing.agentsPillGap) {
                switch model.phase {
                case .loading:
                    // The spinner where the agent's mark goes, then the pill's name: one short pill.
                    Spinner(size: NewTaskSizing.agentSpinner)
                    Text("Agents")
                case .failed:
                    Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                    Text("Couldn't load agents")
                case .loaded(let offer):
                    let shown = model.shownAgents(offer)
                    if let first = shown.first {
                        // The agent's name (its model, effort and mode have their own pills); with
                        // several, the first's name, then "+N", which never shortens.
                        HStack(spacing: Spacing.xs) {
                            Text(first.name).fixedSize()
                            if shown.count > 1 { Text("+\(shown.count - 1)").fixedSize() }
                        }
                    } else {
                        Image(systemName: "person.crop.circle.badge.exclamationmark").accessibilityHidden(true)
                        Text("No agents")
                    }
                }
                NewTaskPillChevron()
            }
            .modifier(NewTaskPillLabel(isError: isError))
        }
        .menuActionDismissBehavior(.disabled)
        .menuOrder(.fixed)
        .disabled(model.isSent)
        .accessibilityLabel("Agents")
        .accessibilityValue(value)
        .accessibilityIdentifier("taskComposer.agents")
    }

    @ViewBuilder private var menu: some View {
        switch model.phase {
        case .loading:
            // True while it shows: this Mac has not sent its agents to this phone yet.
            Button("Loading agents…") {}
                .disabled(true)
                .accessibilityIdentifier("taskComposer.agents.loading")
        case .failed(let message):
            Button {} label: {
                Text("Couldn't load the agents")
                Text(message)
            }
            .disabled(true)
            .accessibilityIdentifier("taskComposer.agents.failed")
            Button("Try Again", systemImage: "arrow.clockwise") { Task { await model.reload() } }
                .accessibilityIdentifier("taskComposer.agents.retry")
        case .loaded(let offer):
            if offer.agents.isEmpty {
                Button {} label: {
                    Text("No agents")
                    Text(offer.unavailableReason ?? "No agents are set up in cmux on this Mac.")
                }
                .disabled(true)
                .accessibilityIdentifier("taskComposer.agents.empty")
            }
            Section(model.shown.picks.count > 1 ? "Each gets its own workspace · up to \(NewTaskDraft.agentLimit)" : "Pick several to run it on each") {
                ForEach(offer.agents) { agent in
                    item(agent, in: offer)
                }
            }
        }
    }

    private func item(_ agent: NewTaskAgent, in offer: NewTaskOffer) -> some View {
        let on = model.isPicked(agent, in: offer)
        return Button {
            switch model.toggle(agent, in: offer) {
            case .added, .removed: Haptics.selection()
            case .keptLast, .atLimit: Haptics.warning()
            case .unavailable: break
            }
        } label: {
            if on {
                Label(agent.name, systemImage: "checkmark")
            } else {
                Text(agent.name)
            }
            if let reason = agent.unavailableReason {
                Text(reason)
            } else if offer.defaultAgentID == agent.id {
                Text("Default on this Mac")
            }
        }
        .disabled(!agent.canStart)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("taskComposer.agent.\(agent.id)")
    }

    private var isError: Bool {
        switch model.phase {
        case .failed: true
        case .loaded(let offer): model.shownAgents(offer).isEmpty
        case .loading: false
        }
    }

    private var value: String {
        switch model.phase {
        case .loading: "Loading"
        case .failed(let message): message
        case .loaded(let offer):
            model.shownAgents(offer).map { agent in [agent.name, model.modelName(agent)].compactMap { $0 }.joined(separator: ", ") }
                .joined(separator: "; ")
        }
    }
}

/// The settings of the agents that run the task. One agent: its Model, Effort, Mode and other
/// options, each a pill. Several: one pill whose menu has a submenu per agent.
struct NewTaskSettingsPills: View {
    let model: NewTaskModel

    var body: some View {
        if let offer = model.offer {
            let shown = model.shownAgents(offer)
            if shown.count == 1, let agent = shown.first {
                NewTaskSettingsMenus(model: model, agent: agent, style: .pills)
                    .disabled(model.isSent)
            } else if shown.count > 1 {
                Menu {
                    ForEach(shown) { agent in
                        Menu {
                            NewTaskSettingsMenus(model: model, agent: agent)
                        } label: {
                            Text(agent.name)
                            Text(model.summary(agent))
                        }
                        .accessibilityIdentifier("taskComposer.settings.\(agent.id)")
                    }
                } label: {
                    HStack(spacing: NewTaskSizing.settingPillGap) {
                        Image(systemName: "slider.horizontal.below.rectangle").foregroundStyle(Palette.label2)
                        Text("Each agent's settings")
                        NewTaskPillChevron()
                    }
                    .fixedSize()
                    .modifier(NewTaskPillLabel(isError: false))
                }
                .menuOrder(.fixed)
                .disabled(model.isSent)
                .accessibilityIdentifier("taskComposer.settings")
            }
        }
    }
}
