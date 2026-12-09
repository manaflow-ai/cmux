/// The lists one ``WorkspaceSync`` refresh task runs, one after another, and who waits for which.
///
/// A caller asks for a list (``ask(joining:)``) and waits for that one only (``wait(for:)``): the
/// list out now when it joins one, else the next list to start. Every caller that asks while a list is
/// out shares that next list, so lists coalesce to one more however many are asked for, and no caller
/// waits for a list asked for after its own. Before, every caller waited for the task's whole chain,
/// and each list asked for while another was out added one more to it (Workspaces' pull to refresh
/// on a busy Mac waited tens of seconds, 2026-12-05).
@MainActor
final class ListRuns {
    /// Lists started, and finished with an answer applied.
    private(set) var started = 0
    private(set) var finished = 0
    /// The last list a caller waits for: the task starts lists until it has started this one.
    private var wanted = 0
    /// The task ended (an answer failed, the line went): nobody waits any longer.
    private var ended = false
    private var waiting: [(list: Int, resume: CheckedContinuation<Void, Never>)] = []

    /// A list is out: started, not answered yet.
    var listing: Bool { started > finished }
    /// A caller waits for a list not started yet.
    var wantsAnother: Bool { started < wanted }

    /// The list a caller asking now waits for. `joining`: the list out now will do; otherwise (or
    /// with none out) the next one to start, which every caller asking before it starts shares.
    func ask(joining: Bool) -> Int {
        let list = joining && listing ? started : started + 1
        wanted = max(wanted, list)
        return list
    }

    /// The next list starts.
    func start() { started += 1 }

    /// The list out answered: its callers go on.
    func finish() {
        finished = started
        release { $0 <= finished }
    }

    /// The task ended, answered or not: everyone still waiting goes on (they read the sync's error).
    func end() {
        ended = true
        release { _ in true }
    }

    /// Returns once list `list` has answered, or the task ended.
    func wait(for list: Int) async {
        guard !ended, finished < list else { return }
        await withCheckedContinuation { waiting.append((list, $0)) }
    }

    private func release(_ answered: (Int) -> Bool) {
        let ready = waiting.filter { answered($0.list) }
        waiting.removeAll { answered($0.list) }
        for waiter in ready { waiter.resume.resume() }
    }
}
