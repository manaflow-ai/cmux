import Foundation

extension StudioDevice {
    func processChat(_ event: StudioMessage) {
        let id = event["tab"] as? String ?? ""
        let kind = event["type"] as? String
        var needsTitle = false
        var workspaces = event["workspaces"] as? [StudioMessage] ?? []
        if let item = event["workspace"] as? StudioMessage { workspaces.append(item) }
        for update in workspaces {
            guard let wid = update["id"] as? String, let name = update["name"] as? String, StudioKey.valid(wid) else { continue }
            history.names[wid] = name
            guard let w = layout.works.firstIndex(where: { $0.id == wid }) else { continue }
            let previous = layout.works[w]
            let title = update["title"] as? String ?? ""
            if previous.name != name || !title.isEmpty && title != previous.title {
                layout.works[w].name = name
                if !title.isEmpty { layout.works[w].title = title }
                else if previous.name.isEmpty && !previous.title.isEmpty {
                    request("renameWork", work: wid, fields:["text":previous.title])
                }
                needsTitle = true
                persist()
            }
        }

        var threads = event["threads"] as? [StudioMessage] ?? []
        if let item = event["thread"] as? StudioMessage { threads.append(item) }
        for fresh in threads.compactMap(StudioThread.init) {
            let old = history.threads[fresh.tab]
            guard old.map({ $0.sequence <= fresh.sequence && $0.work == fresh.work }) ?? true else { continue }
            history.threads[fresh.tab] = fresh
            guard let i = position(fresh.tab), layout.works[i.w].id == fresh.work, let current = tab(fresh.tab), current.kind == .chat else { continue }
            if !current.sent {
                update(fresh.tab) { $0.sent = true; $0.agent = fresh.agent }
            }
            if fresh.turn == current.pending?.id { accepted(fresh.tab, receipt: fresh.turn) }
            if old?.title != fresh.title || old?.state != fresh.state { needsTitle = true }
        }
        if needsTitle { publish(save: false) }
        guard let i = position(id), event["work"] as? String == layout.works[i.w].id, tab(id)?.kind == .chat else { return }
        if kind == "event", let row = event["entry"] as? StudioMessage {
            history.log(id).merge([row])
        } else if kind == "accepted", let receipt = event["id"] as? String {
            accepted(id, receipt: receipt)
        }
        pages[id]?.refresh()
    }

    func watch(_ id: String, before: Int = 0) {
        guard online, let i = position(id), tab(id)?.sent == true else { return }
        let log = history.log(id)
        let after = before > 0 ? 0 : log.through
        let w = layout.works[i.w].id
        request(before > 0 ? "history" : "watch", work:w, tab:id, fields:["limit":160, "after":after, "before":before]) { [weak self, weak log] data in
            guard let self, let log, data["tab"] as? String == id, data["work"] as? String == w,
                  data["type"] as? String == "history" else { return }
            let page = data["entries"] as? [StudioMessage] ?? []
            let more = data["more"] as? Bool == true
            if after == 0 { log.more = more }
            log.merge(page, initial: after == 0 && before == 0)
            self.pages[id]?.refresh()
            if after > 0, more, log.through > after { self.watch(id) }
        }
    }

    func submit(_ id: String) {
        guard online, let tab = tab(id), tab.kind == .chat, !tab.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              tab.pending == nil, history.threads[id]?.busy != true else { return }
        guard tab.draft.utf8.count <= 256 << 10 else { return problem("Keep the message under 256 KiB.", tab:id) }
        let submission = StudioSubmission(id:StudioKey.make(), text:tab.draft, agent:tab.agent, model:tab.model,
                                          effort:tab.agent == .codex ? tab.effort : "", mode:tab.agent == .codex ? tab.mode : "")
        stagedTurns[id] = submission.id
        update(id) { $0.pending = submission; $0.draft = "" }
        history.problems[id] = nil
        pages[id]?.refresh()
        // A killed app can always ask about the original submission id. It never
        // creates a replacement turn just because the acknowledgement was lost.
        flush()
    }

    func deliver(_ id: String) {
        guard online, stagedTurns[id] == nil, let p = tab(id)?.pending, let i = position(id), launchesInFlight.insert(p.id).inserted else { return }
        history.retryable.remove(id)
        let work = layout.works[i.w]
        request("send", work:work.id, tab:id, fields:["id":p.id, "agent":p.agent.rawValue, "model":p.model, "effort":p.effort,
                                              "mode":p.mode, "text":p.text, "template":work.name.isEmpty ? work.template : ""]) { [weak self] reply in
            guard let self else { return }
            self.launchesInFlight.remove(p.id)
            guard let pending = self.tab(id)?.pending, pending.id == p.id else { return }
            if reply["type"] as? String == "accepted" {
                self.accepted(id, receipt:p.id)
            } else if reply["interrupted"] as? Bool == true {
                self.problem("Waiting for a delivery receipt.", tab:id)
            } else if reply["type"] as? String == "error" {
                self.returnToDraft(id)
                self.problem(reply["text"] as? String ?? "Message failed.", tab:id)
            }
        }
        pages[id]?.refresh()
    }

    private func accepted(_ id: String, receipt: String) {
        guard tab(id)?.pending?.id == receipt else { return }
        history.retryable.remove(id)
        history.problems[id] = nil
        update(id) { $0.pending = nil; $0.sent = true }
        if history.cancelAfter.remove(id) != nil, history.threads[id]?.turn == receipt { cancel(id) }
        pages[id]?.refresh()
    }

    func reconcile(_ id: String) {
        guard stagedTurns[id] == nil, let p = tab(id)?.pending, let i = position(id), online,
              !launchesInFlight.contains(p.id) || history.cancelAfter.contains(id) else { return }
        let op = history.cancelAfter.contains(id) ? "withdraw" : "delivery"
        request(op, work:layout.works[i.w].id, tab:id, fields:["id":p.id]) { [weak self] event in
            guard let self, self.tab(id)?.pending?.id == p.id else { return }
            switch event["type"] as? String {
            case "accepted": self.accepted(id, receipt:p.id); self.watch(id)
            case "withdrawn": self.returnToDraft(id)
            case "unknown":
                self.history.retryable.insert(id)
                self.problem("No receipt yet. Retry uses the same message ID.", tab:id)
            default: self.problem("Unable to check delivery.", tab:id)
            }
        }
    }

    func returnToDraft(_ id: String) {
        guard let p = tab(id)?.pending else { return }
        stagedTurns[id] = nil
        history.cancelAfter.remove(id)
        history.retryable.remove(id)
        history.problems[id] = nil
        update(id) { tab in
            tab.draft = p.text + (tab.draft.isEmpty ? "" : "\n" + tab.draft)
            tab.pending = nil
        }
        pages[id]?.refresh()
    }

    func cancel(_ id: String) {
        guard let i = position(id), online else { return }
        if stagedTurns[id] != nil {
            returnToDraft(id)
        } else if tab(id)?.pending != nil {
            history.cancelAfter.insert(id)
            reconcile(id)
        } else if let run = history.threads[id], run.busy {
            request("cancel", work:layout.works[i.w].id, tab:id, fields:["id":run.turn])
        }
    }

    func problem(_ text: String, tab: String) {
        history.problems[tab] = String(text.prefix(1024))
        pages[tab]?.refresh()
    }
}
