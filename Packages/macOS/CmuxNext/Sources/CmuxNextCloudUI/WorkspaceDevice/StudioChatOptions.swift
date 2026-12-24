import AppKit
import CmuxNextDesign

extension StudioChatPage {
    @objc func setModel() {
        guard let device, let tab = device.tab(id), let window else { return }
        var spec = CmuxDialogSpec(
            usesTransientMaterial: true, title: tab.agent.title,
            lines: ["Leave the model blank to use this agent’s default."],
            fields: [.text("model", initial: tab.model, label: "Model", placeholder: "Agent default")],
            buttons: [.cancel(), .ok("Save")], identifier: "cmux.device.chat.options"
        )
        if tab.agent == .codex {
            spec.fields.append(.choice(id: "effort", label: "Reasoning", options: [
                .init(label: "Default", value: ""), .init(label: "Low", value: "low"),
                .init(label: "Medium", value: "medium"), .init(label: "High", value: "high"),
                .init(label: "Extra high", value: "xhigh")
            ], selected: tab.effort))
            spec.fields.append(.choice(id: "mode", label: "Permissions", options: [
                .init(label: "Default", value: ""), .init(label: "Read only", value: "read-only"),
                .init(label: "Ask", value: "ask"), .init(label: "Deny", value: "deny"),
                .init(label: "Workspace", value: "workspace")
            ], selected: tab.mode))
        }
        CmuxDialogCenter.shared.present(spec, in: .window(window)) { [weak self] answer in
            guard let self, answer.button == "ok", let device = self.device,
                  device.tab(self.id)?.agent == tab.agent else { return }
            let name = (answer.text("model") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.isEmpty || name.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9_./:+@-]{0,159}\z"#, options: .regularExpression) != nil else {
                return device.problem("Enter a model name with no spaces.", tab: self.id)
            }
            device.update(self.id) {
                $0.model = name
                $0.mode = answer.text("mode") ?? ""
                $0.effort = answer.text("effort") ?? ""
            }
            self.refresh()
        }
    }
}
