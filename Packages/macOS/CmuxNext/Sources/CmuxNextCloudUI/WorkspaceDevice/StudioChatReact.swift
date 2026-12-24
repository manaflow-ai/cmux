import CmuxNextSettings
import Foundation

nonisolated extension StudioAgent {
    /// Only Codex takes a reasoning level and a permission mode from the Cloud helper.
    var efforts: [String] { self == .codex ? ["low", "medium", "high", "xhigh"] : [] }
    var modes: [String] { self == .codex ? ["read-only", "ask", "deny", "workspace"] : [] }
}

/// What the page holds of the log and the draft, so a publish carries only what changed.
struct StudioPageCopy {
    private var first = 0
    private var last = 0
    private var count = 0
    private var draft: String?
    private(set) var draftEpoch = 0

    /// The rows to send, and the seq they follow (0: they are the whole log). Older history, a row
    /// that fills a gap and a log that was reset all send the whole log again.
    mutating func rows(of log: StudioLog, whole: Bool) -> (after: Int, rows: [StudioRow]) {
        let all = log.rows.keys.sorted()
        let fresh = all.filter { $0 > last }
        let extends = !whole && count > 0 && all.first == first && all.count == count + fresh.count
        let after = extends ? last : 0
        // A new page's whole log leaves the others' place alone: they skip the rows they hold.
        if !whole || count == 0 { (first, last, count) = (all.first ?? 0, all.last ?? 0, all.count) }
        return (after, (extends ? fresh : all).compactMap { log.rows[$0] })
    }

    /// The page typed or sent this itself, so it needs no telling.
    mutating func typed(_ text: String) { draft = text }

    /// A draft the page did not write (a message given back) moves the epoch, and the page takes it.
    mutating func epoch(for text: String) -> Int {
        if draft != text { draft = text; draftEpoch += 1 }
        return draftEpoch
    }
}

// React presentation bridge for the fexe Cloud Studio chat page.
extension StudioChatPage {
    func reactSnapshot(whole: Bool) -> JSONValue {
        guard let device, let tab = device.tab(id) else { return .object([:]) }
        let log = device.history.log(id)
        let thread = device.history.threads[id]
        let retry = device.history.retryable.contains(id)
        let rows = pageCopy.rows(of: log, whole: whole)
        let notice = [device.warning, device.online ? "" : device.detail, device.history.problems[id] ?? "", device.pressure]
            .first { !$0.isEmpty } ?? ""
        var value: [String: JSONValue] = [
            "session": .string(id),
            "workspace": .string(device.history.names[work] ?? device.layout.works.first { $0.id == work }?.name ?? ""),
            "agent": .string(tab.agent.rawValue),
            "agents": .array(StudioAgent.allCases.map { .object(["id": .string($0.rawValue), "name": .string($0.title)]) }),
            "model": .string(tab.model), "effort": .string(tab.effort), "mode": .string(tab.mode),
            "efforts": .array(tab.agent.efforts.map(JSONValue.string)),
            "modes": .array(tab.agent.modes.map(JSONValue.string)),
            "draft": .string(tab.draft), "draftEpoch": .number(Double(pageCopy.epoch(for: tab.draft))),
            "after": .number(Double(rows.after)), "rows": .array(rows.rows.map(Self.page)), "more": .bool(log.more),
            "sent": .bool(tab.sent || tab.pending != nil),
            "busy": .bool(thread?.busy == true || (tab.pending != nil && !retry)),
            "stopping": .bool(thread?.state == "stopping" || device.history.cancelAfter.contains(id)),
            "link": .string(device.online ? "online" : device.link.name), "notice": .string(notice), "retryable": .bool(retry)
        ]
        if let pending = tab.pending {
            value["pending"] = .object(["id": .string(pending.id), "text": .string(pending.text)])
        }
        if device.online, let thread, thread.state == "waiting", let row = log.unanswered(turn: thread.turn), !row.id.isEmpty {
            value["question"] = Self.page(row)
        }
        return .object(value)
    }

    private static func page(_ row: StudioRow) -> JSONValue {
        .object([
            "seq": .number(Double(row.seq)), "at": .number(Double(row.at)), "kind": .string(row.kind), "turn": .string(row.turn),
            "id": .string(row.id), "label": .string(row.label), "text": .string(row.text),
            "choices": .array(row.choices.map(JSONValue.string))
        ])
    }

    func reactPerform(_ intent: StudioPageIntent) {
        guard let device, let tab = device.tab(id) else { return }
        let busy = device.history.threads[id]?.busy == true || tab.pending != nil
        switch intent {
        case .draft(let text):
            pageCopy.typed(text)
            device.update(id) { $0.draft = text }
            device.warm()
        case .submit(let text):
            device.update(id) { $0.draft = text }
            // The page empties its composer as it sends. A message the device refuses stays the
            // draft, which moves the epoch and puts the text back.
            pageCopy.typed("")
            device.submit(id)
            refresh()
        case .cancel: if device.online { device.cancel(id) }
        case .retry: if device.online, device.history.retryable.contains(id) { device.deliver(id) }
        case .answer(let question, let text): reactAnswer(id: question, text: text)
        case .agent(let agent):
            // The first message fixes the agent on the helper.
            guard !tab.sent, tab.pending == nil, tab.agent != agent else { return refresh() }
            device.update(id) { $0.agent = agent; $0.model = ""; $0.effort = ""; $0.mode = "" }
            device.warm()
            refresh()
        case .configure(let effort, let mode):
            guard tab.agent == .codex, !busy else { return refresh() }
            device.update(id) {
                if let effort { $0.effort = effort }
                if let mode { $0.mode = mode }
            }
            refresh()
        case .model: if !busy { setModel() }
        case .reconnect: if !device.online { device.reconnect() }
        case .history:
            let log = device.history.log(id)
            if log.more { device.watch(id, before: log.first) }
        case .openURL(let url): activate(.url(url))
        case .openTerminal: openTerminal()
        case .openBrowser: openBrowser()
        case .options: showOptions()
        }
    }

    private func reactAnswer(id answerID: String, text: String) {
        guard let device, device.online, !answering else { return }
        answering = true
        device.request("answer", work: work, tab: id, fields: ["id": answerID, "text": text]) { [weak self] reply in
            guard let self else { return }
            self.answering = false
            if reply["type"] as? String == "error" {
                self.device?.problem(reply["text"] as? String ?? "Answer could not be delivered.", tab: self.id)
            }
        }
    }
}

extension StudioDevice.Link {
    /// The word the page and nothing else reads.
    var name: String {
        switch self {
        case .starting: "starting"
        case .offline: "offline"
        case .online: "online"
        case .signin: "signin"
        case .unpaired: "unpaired"
        case .missing: "missing"
        case .recovery: "recovery"
        }
    }
}
