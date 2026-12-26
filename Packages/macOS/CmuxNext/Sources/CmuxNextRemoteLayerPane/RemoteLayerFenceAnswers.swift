import CmuxRemoteLayerWire
import os

/// The fences a helper has answered, as the pane's channel reads them, off the main thread: a deadline that runs while
/// the channel's message for an answer still waits for the main thread sees the answer. A commit that carried a fence
/// (`resized`) answers it and every older one (the helper releases those with that commit); the helper letting a fence
/// go (`fenceReleased`: it could not draw it in time) answers that one only, which may come before older ones it still
/// holds.
nonisolated final class RemoteLayerFenceAnswers: Sendable {
    private struct Answers {
        /// Every fence through this one is answered.
        var through: UInt64 = 0
        /// Fences after `through` the helper let go.
        var above: Set<UInt64> = []
        var newest: UInt64 = 0
        var released = 0
    }

    private let answers = OSAllocatedUnfairLock(initialState: Answers())

    /// The newest fence answered.
    var latest: UInt64 { answers.withLock { $0.newest } }
    /// How many answers were the helper letting fences go.
    var released: Int { answers.withLock { $0.released } }

    func isAnswered(_ number: UInt64) -> Bool {
        answers.withLock { number <= $0.through || $0.above.contains(number) }
    }

    /// The channel read an answer to fence `number`: a commit that carried it, or the helper letting it go (`released`).
    func answered(_ number: UInt64, released: Bool = false) {
        answers.withLock { answers in
            answers.newest = max(answers.newest, number)
            if released {
                answers.released += 1
                if number > answers.through { answers.above.insert(number) }
            } else {
                answers.through = max(answers.through, number)
            }
            while answers.above.remove(answers.through + 1) != nil { answers.through += 1 }
            answers.above = answers.above.filter { $0 > answers.through }
        }
    }

    /// What the channel calls with each message, off the main thread.
    var peek: @Sendable (RemoteLayerMessage) -> Void {
        { [self] message in
            switch message {
            case .resized(let resized): if let fence = resized.fence { answered(fence) }
            case .fenceReleased(let released): answered(released.fence, released: true)
            default: break
            }
        }
    }
}
