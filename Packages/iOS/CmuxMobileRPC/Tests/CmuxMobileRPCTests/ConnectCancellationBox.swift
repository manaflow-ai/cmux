import Foundation

actor ConnectCancellationBox {
    private var task: Task<Data, any Error>?

    func set(_ task: Task<Data, any Error>) {
        self.task = task
    }

    func cancelWhenSet() async {
        let waitDeadline11 = ContinuousClock.now + .seconds(60)
        while task == nil, ContinuousClock.now < waitDeadline11 {
            await Task.yield()
        }
        if task == nil { fatalError("timed out after 60 s waiting for: task == nil") }
        task?.cancel()
    }
}
