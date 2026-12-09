/// `work`'s answer, or `fallback` once `deadline` passes, without waiting for `work` to stop: a call that does not stop
/// on cancel (an install-token mint) is still bounded, where a task group would wait for its child. The late work is
/// cancelled and its answer dropped.
public nonisolated struct CloudFirstAnswer {
    public nonisolated init() {}
    public static func value<T: Sendable>(within deadline: Duration, otherwise fallback: T,
                                          _ work: @escaping @Sendable () async -> T) async -> T {
        await race(deadline, work) ?? fallback
    }

    /// `operation`'s value, or nil once `limit` passed first. Never joins a late `operation` (one that ignores
    /// its cancellation), unlike a task group, which waits for every child before it returns.
    static func race<T: Sendable>(_ limit: Duration, _ operation: @escaping @Sendable () async -> T) async -> T? {
        let (results, sink) = AsyncStream.makeStream(of: T?.self)
        // task-owner: the operation; its late value goes to a finished stream
        let work = Task { sink.yield(await operation()); sink.finish() }
        // task-owner: the deadline; cancelled by the answer
        let timer = Task {
            // wakeup-allow: one-shot deadline of one bounded read
            try? await Task.sleep(for: limit)
            sink.yield(nil)
            sink.finish()
        }
        var first: T?
        for await value in results { first = value; break }
        timer.cancel()
        if first == nil { work.cancel() }
        return first
    }
}
