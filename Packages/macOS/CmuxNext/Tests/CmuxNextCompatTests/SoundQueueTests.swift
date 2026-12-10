#if canImport(AppKit)
import AppKit
@testable import CmuxNextCompat
import Darwin
import Testing

/// App sounds load and play on ``SoundQueue``, never the main thread (#79699: `NSSound.play()`
/// stalled the main thread for 491 ms, a chat's finish sound).
@Suite(.serialized) struct SoundQueueTests {
    /// What the queued calls saw, read after ``SoundQueue/drain()``.
    nonisolated final class Log<Item: Sendable>: Sendable {
        let items = Mutex([Item]())
        func add(_ item: Item) { items.withLock { $0.append(item) } }
        var all: [Item] { items.withLock { $0 } }
    }

    /// A call from the main thread returns at once; its gate and its sound run on the queue.
    @Test func aSoundAskedForOnTheMainThreadRunsOffIt() async {
        let threads = Log<Bool>()
        let sounds = SoundQueue()
        await MainActor.run {
            sounds.play(named: "Glass", volume: 0, if: {
                threads.add(pthread_main_np() != 0)
                return false // the gate refuses: nothing sounds in the test
            })
        }
        await sounds.drain()
        #expect(threads.all == [false])
    }

    /// Calls run in the order they were made (a stop after a play stops that play).
    @Test func callsRunInOrder() async {
        let order = Log<Int>()
        let sounds = SoundQueue()
        for index in 0..<5 {
            sounds.play(named: "Glass", volume: 0, if: {
                order.add(index)
                return false
            })
        }
        await sounds.drain()
        #expect(order.all == [0, 1, 2, 3, 4])
    }

    /// A missing file is no crash and no main-thread read: the queue reads it and gives up.
    @Test func aMissingFileIsDropped() async {
        let sounds = SoundQueue()
        await MainActor.run { sounds.play(contentsOfFile: "/nonexistent-\(UInt64.random(in: 0...UInt64.max)).aiff", volume: 0) }
        await sounds.drain()
    }
}
#endif
