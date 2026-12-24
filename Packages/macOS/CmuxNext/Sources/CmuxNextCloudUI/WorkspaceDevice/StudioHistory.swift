import Foundation

typealias StudioMessage = [String: Any]

/// Tab metadata stays resident so a background agent can change the strip's
/// title and status. Transcript pages belong to visible or recently used views.
struct StudioThread {
    let tab: String
    let work: String
    let title: String
    let agent: StudioAgent
    let turn: String
    let state: String
    let sequence: Int
    let updated: Int
    let model: String
    let mode: String
    let effort: String
    var busy: Bool { ["starting", "running", "waiting", "stopping"].contains(state) }

    init?(_ m: StudioMessage) {
        guard let id = m["tab"] as? String, let w = m["work"] as? String, StudioKey.valid(id), StudioKey.valid(w),
              let raw = m["agent"] as? String, let provider = StudioAgent(rawValue: raw) else { return nil }
        tab = id
        work = w
        title = (m["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? provider.title
        turn = m["turn"] as? String ?? ""
        state = m["state"] as? String ?? ""
        sequence = m["seq"] as? Int ?? 0
        updated = m["updated"] as? Int ?? 0
        model = m["model"] as? String ?? ""
        mode = m["mode"] as? String ?? ""
        effort = m["effort"] as? String ?? ""
        agent = provider
    }
}

struct StudioRow {
    let seq: Int
    /// Unix milliseconds; 0 from a helper that sends no time.
    let at: Int
    let kind: String
    let id: String
    let label: String
    let turn: String
    var text: String
    let choices: [String]
    init?(_ m: StudioMessage) {
        guard let kind = m["kind"] as? String, let n = m["seq"] as? Int, n > 0 else { return nil }
        self.kind = kind
        seq = n
        at = m["at"] as? Int ?? 0
        id = m["id"] as? String ?? ""
        label = m["label"] as? String ?? ""
        turn = m["turn"] as? String ?? ""
        text = m["text"] as? String ?? ""
        choices = m["choices"] as? [String] ?? []
    }
}

final class StudioLog {
    var rows = [Int: StudioRow]()
    var more = false
    var through = 0
    var previous = 0
    var first: Int { rows.keys.min() ?? 0 }
    var revision = 0

    func merge(_ messages: [StudioMessage], initial: Bool = false) {
        let batch = messages.compactMap(StudioRow.init)
        guard !batch.isEmpty else { return }
        if initial, let n = batch.first?.seq { through = n - 1 }
        for row in batch { rows[row.seq] = row }
        while through < Int.max, rows[through + 1] != nil { through += 1 }
        revision &+= 1
    }

    func visibleRows() -> [StudioRow] {
        var entries = [StudioRow]()
        for n in rows.keys.sorted() {
            guard let row = rows[n] else { continue }
            if row.kind == "text", let last = entries.last, last.kind == "text", last.turn == row.turn {
                entries[entries.count - 1].text += row.text
            } else { entries.append(row) }
        }
        return entries
    }

    func unanswered(turn: String) -> StudioRow? {
        var answered = Set<String>()
        for n in rows.keys.sorted(by: >) {
            guard let row = rows[n], row.turn == turn else { continue }
            if row.kind == "answer" { answered.insert(row.id) }
            if (row.kind == "approval" || row.kind == "question") && !answered.contains(row.id) { return row }
        }
        return nil
    }
}

final class StudioHistory {
    var threads = [String: StudioThread]()
    var logs = [String: StudioLog]()
    var names = [String: String]()
    var problems = [String: String]()
    var retryable = Set<String>()
    var cancelAfter = Set<String>()
    func log(_ id: String) -> StudioLog {
        if let known = logs[id] { return known }
        let log = StudioLog()
        logs[id] = log
        return log
    }
    func reset() {
        names.removeAll()
        threads.removeAll()
        logs.removeAll()
        problems.removeAll()
        retryable.removeAll()
        cancelAfter.removeAll()
    }
    func forget(_ id: String) { logs[id] = nil; problems[id] = nil }
}
