/// Main-actor storage the workers of ``mainActorFanOut(_:limit:_:)`` read and write, so nothing
/// they carry need be `Sendable`.
@MainActor
private final class FanOutSlots<Item, Answer> {
    let items: [Item]
    let step: @MainActor (Item) async -> Answer
    var answers: [Answer?]
    var started = 0

    init(_ items: [Item], _ step: @escaping @MainActor (Item) async -> Answer) {
        self.items = items
        self.step = step
        answers = Array(repeating: nil, count: items.count)
    }

    /// Steps the items no other worker has taken, one after another.
    func work() async {
        while started < items.count {
            let index = started
            started += 1
            answers[index] = await step(items[index])
        }
    }

    // A generic main-actor class's isolated deinit crashes the Release optimizer (#23050).
    nonisolated deinit {}
}

/// Runs one main-actor step per item, at most `limit` at a time, so a slow item holds back only
/// itself: the steps interleave at their awaits (a subprocess, a socket read), and a step that
/// ends starts the next item. Answers come back in the items' order. Cloud access triage asks
/// each machine this way (#13325).
@MainActor
public func mainActorFanOut<Item, Answer>(_ items: [Item], limit: Int, _ step: @escaping @MainActor (Item) async -> Answer) async -> [Answer] {
    let slots = FanOutSlots(items, step)
    // Unstructured workers rather than a task group: the region-based isolation checker rejects
    // `addTask` here ("pattern ... does not understand how to check").
    let workers = (0..<min(max(limit, 1), items.count)).map { _ in Task { @MainActor in await slots.work() } }
    for worker in workers { await worker.value }
    return slots.answers.compactMap(\.self)
}
