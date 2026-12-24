import CmuxNextSettings

// React presentation bridge for the fexe Cloud Studio chat page.
extension StudioChatPage {

    func reactSnapshot() -> JSONValue {
        guard let device, let tab = device.tab(id) else { return .object([:]) }
        let log = device.history.log(id)
        let thread = device.history.threads[id]
        let retry = device.history.retryable.contains(id)
        let running = thread?.busy == true || (tab.pending != nil && !retry)
        var rows = log.visibleRows().map { row in
            JSONValue.object([
                "kind": .string(row.kind), "text": .string(row.text), "label": .string(row.label),
                "id": .string(row.id), "choices": .array(row.choices.map(JSONValue.string))
            ])
        }
        if let pending = tab.pending {
            rows.append(.object(["kind": .string("user"), "text": .string(pending.text), "label": .string("You")]))
        }
        let question = log.unanswered(turn: thread?.turn ?? "").map { row in
            JSONValue.object(["id": .string(row.id), "text": .string(row.text), "choices": .array(row.choices.map(JSONValue.string))])
        }
        let status: String
        if !device.warning.isEmpty { status = device.warning }
        else if !device.online { status = device.detail.isEmpty ? "Draft on this Mac" : device.detail }
        else if let problem = device.history.problems[id], !problem.isEmpty { status = problem }
        else if !device.pressure.isEmpty { status = device.pressure }
        else if let thread, thread.state == "waiting" { status = "Waiting for your response" }
        else if let thread, thread.state == "stopping" { status = "Stopping…" }
        else if running { status = "Working…" }
        else { status = [tab.model, tab.effort.capitalized, "Return to send", "Shift-Return for a new line"].filter { !$0.isEmpty }.joined(separator: "  ·  ") }
        var value: [String: JSONValue] = [
            "workspace": .string(device.history.names[work] ?? device.layout.works.first { $0.id == work }?.caption ?? "Cloud workspace"),
            "agent": .string(tab.agent.title), "model": .string(tab.model), "effort": .string(tab.effort),
            "draft": .string(tab.draft), "rows": .array(rows), "pending": .bool(running),
            "online": .bool(device.online), "status": .string(status), "retryable": .bool(retry)
        ]
        if let question { value["question"] = question }
        return .object(value)
    }

    func reactDraft(_ text: String) {
        guard let device else { return }
        device.update(id) { $0.draft = text }
        device.warm()
    }

    func reactSubmit() {
        guard let device, let tab = device.tab(id), device.online, tab.pending == nil,
              device.history.threads[id]?.busy != true else { return }
        device.submit(id)
    }

    func reactCancel() {
        guard let device, device.online else { return }
        device.cancel(id)
    }

    func reactRetry() {
        guard let device, device.online, device.history.retryable.contains(id) else { return }
        device.deliver(id)
    }

    func reactAnswer(id answerID: String, text: String) {
        guard let device, device.online, !answering, !answerID.isEmpty else { return }
        answering = true
        device.request("answer", work: work, tab: id, fields: ["id": answerID, "text": text]) { [weak self] reply in
            guard let self else { return }
            self.answering = false
            if reply["type"] as? String == "error" {
                self.device?.problem(reply["text"] as? String ?? "Answer could not be delivered.", tab: self.id)
            }
        }
    }

    func reactAgent(_ title: String) {
        guard let agent = StudioAgent.allCases.first(where: { $0.title == title }) else { return }
        device?.update(id) { $0.agent = agent; $0.model = ""; $0.effort = ""; $0.mode = "" }
        device?.warm()
    }
}
