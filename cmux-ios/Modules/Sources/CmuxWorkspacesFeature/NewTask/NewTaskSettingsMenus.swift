import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// One agent's settings for a new task, each its own picker on what the Mac lists for it: Model,
/// Effort (the model's levels), Mode (the modes this phone may start in) and each of the agent's
/// other options. A picker starts on the person's last pick for the agent; one the Mac lists
/// nothing for is left out.
struct NewTaskSettingsMenus: View {
    /// Rows of a menu (several agents: inside each agent's submenu), or pills in the row above
    /// the keyboard (one agent: each setting its own pill).
    enum Style { case rows, pills }

    let model: NewTaskModel
    let agent: NewTaskAgent
    var style: Style = .rows

    var body: some View {
        let pick = model.settled(agent)
        if !agent.models.isEmpty {
            // Each release by its version, the agent's current ones first and the older ones in
            // their own section, as the Mac's picker lists them.
            let releases = agent.releases
            let choice = { (m: NewTaskModelChoice) in NewTaskChoice(id: m.id, name: m.name, detail: m.unavailableReason) }
            picker("Model", id: "model", current: agent.model(pick.model)?.id ?? pick.model,
                   choices: releases.filter(\.isCurrent).map(choice),
                   older: releases.filter { !$0.isCurrent }.map(choice),
                   disabled: Set(releases.filter { $0.unavailableReason != nil }.map(\.id))) { value in
                model.update(agent) {
                    $0.model = value
                    $0.effort = nil
                }
            }
        }
        let efforts = agent.efforts(model: pick.model)
        if !efforts.isEmpty {
            picker("Effort", id: "effort", current: pick.effort, choices: efforts) { value in
                model.update(agent) { $0.effort = value }
            }
        }
        if agent.modes.count > 1 {
            picker("Mode", id: "mode", current: pick.mode, choices: agent.modes) { value in
                model.update(agent) { $0.mode = value }
            }
        }
        // A terminal launch passes the model, effort and mode on the agent's command line, not
        // its other options: their pickers show only for a chat.
        ForEach(model.shown.launch == .chat ? agent.options : []) { option in
            picker(option.name, id: "option.\(option.id)", current: pick.options?[option.id], choices: option.choices,
                   namesSetting: true) { value in
                model.update(agent) { pick in
                    var options = pick.options ?? [:]
                    options[option.id] = value
                    pick.options = options
                }
            }
        }
    }

    /// A menu naming the setting and its pick; inside, the choices with a checkmark.
    /// `namesSetting`: the pill says the setting too ("Fast mode: On"), since its value alone
    /// ("On") says nothing. `older`: choices listed after the rest, under "Older".
    private func picker(_ title: String, id: String, current: String?, choices: [NewTaskChoice],
                        older: [NewTaskChoice] = [], disabled: Set<String> = [], namesSetting: Bool = false,
                        set: @escaping (String) -> Void) -> some View {
        let currentName = current.flatMap { value in (choices + older).first { $0.id == value }?.name } ?? "Default"
        return Menu {
            Picker(title, selection: Binding(get: { current ?? "" }, set: { if !$0.isEmpty { set($0) } })) {
                if current == nil { Text("Default").tag("") }
                ForEach(choices) { choice in
                    if disabled.contains(choice.id) {
                        Text("\(choice.name) — \(choice.detail ?? "Unavailable")").tag(choice.id).selectionDisabled()
                    } else if let detail = choice.detail {
                        // A menu row's title and subtitle: the mode, then what it does.
                        VStack {
                            Text(choice.name)
                            Text(detail)
                        }
                        .tag(choice.id)
                    } else {
                        Text(choice.name).tag(choice.id)
                    }
                }
                if !older.isEmpty {
                    Section("Older") {
                        ForEach(older) { choice in
                            if disabled.contains(choice.id) {
                                Text("\(choice.name) — \(choice.detail ?? "Unavailable")").tag(choice.id).selectionDisabled()
                            } else {
                                Text(choice.name).tag(choice.id)
                            }
                        }
                    }
                }
            }
        } label: {
            switch style {
            case .rows:
                Text(title)
                Text(currentName)
            case .pills:
                HStack(spacing: NewTaskSizing.settingPillGap) {
                    Text(namesSetting ? "\(title): \(currentName)" : currentName)
                    NewTaskPillChevron()
                }
                .fixedSize()
                .modifier(NewTaskPillLabel(isError: false))
            }
        }
        .menuOrder(.fixed)
        .accessibilityLabel("\(agent.name) \(title.lowercased()), \(currentName)")
        .accessibilityIdentifier("taskComposer.\(id).\(agent.id)")
    }
}
