/// Main-actor storage the child tasks of ``mainActorFanOut(_:limit:_:)`` read and write, so nothing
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

    func run(_ index: Int) async { answers[index] = await step(items[index]) }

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
    let first = min(max(limit, 1), items.count)
    await withTaskGroup(of: Void.self) { group in
        while slots.started < first {
            let index = slots.started
            slots.started += 1
            group.addTask { @MainActor in await slots.run(index) }
        }
        while await group.next() != nil, slots.started < items.count {
            let index = slots.started
            slots.started += 1
            group.addTask { @MainActor in await slots.run(index) }
        }
    }
    return slots.answers.compactMap(\.self)
}
