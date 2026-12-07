@testable import CmuxNextCompat
import Observation
import Testing

/// A `withObservationTracking` registration has no cancel before macOS 27: it stays in the registrar of every value its
/// closure read until one of them changes. A bench app at 19.8 GB virtual crashed in
/// `ObservationRegistrar.Context.registerTracking` growing a registrar's dictionary. Three owners armed a new tracking
/// beside one that had not fired: a tracker re-armed over a new shape, a stream that ended, a memo re-keyed (one per
/// sidebar group fold). Each repetition left one more registration, with its change callback, in every registrar.
///
/// The count: a canary each repetition's change callback holds. The Observation runtime holds the callback while the
/// registration is in a registrar, so a canary alive is a registration alive. Over 1,000 repetitions with no value
/// changing, the live ones must stay at the one armed now (never 1,000).
@MainActor @Suite(.serialized)
struct ObservationRegistrationLeakTests {
    @MainActor @Observable final class Model {
        var value = 0
        var other = 0
    }

    /// Canaries alive: each is held by one registration's change callback.
    private nonisolated final class Canaries: Sendable {
        private let alive = Mutex(0)
        var count: Int { alive.withLock { $0 } }
        func make() -> Canary { Canary(self) }
        fileprivate func born() { alive.withLock { $0 += 1 } }
        fileprivate func died() { alive.withLock { $0 -= 1 } }
    }

    private nonisolated final class Canary: Sendable {
        private let canaries: Canaries
        init(_ canaries: Canaries) {
            self.canaries = canaries
            canaries.born()
        }
        deinit { canaries.died() }
        func touch() {}
    }

    private nonisolated final class Calls: Sendable {
        private let calls = Mutex(0)
        var count: Int { calls.withLock { $0 } }
        func add() { calls.withLock { $0 += 1 } }
    }

    private static let repetitions = 1_000

    @Test func aCancelledRegistrationLeavesEveryRegistrarAndNeverCallsBack() {
        let model = Model()
        let canaries = Canaries()
        let calls = Calls()
        for _ in 0..<Self.repetitions {
            let canary = canaries.make()
            let (_, registration) = CancellableTracking.track({ model.value + model.other }) {
                canary.touch()
                calls.add()
            }
            registration.cancel()
        }
        print("cancellable tracking: \(Self.repetitions) armed and cancelled, \(canaries.count) still registered")
        #expect(canaries.count == 0, "\(canaries.count) cancelled registrations are still in the registrars")
        model.value += 1
        #expect(calls.count == 0, "a cancelled registration called back")

        // One left armed fires once, and its registration goes.
        let canary = canaries.make()
        let (_, armed) = CancellableTracking.track({ model.value }) {
            canary.touch()
            calls.add()
        }
        _ = consume canary
        #expect(canaries.count == 1)
        model.value += 1
        model.value += 1
        #expect(calls.count == 1)
        #expect(armed.isEnded)
        armed.cancel()
        #expect(canaries.count == 0)
    }

    @Test func aTrackerReArmedOverNewShapesKeepsOneRegistration() {
        let model = Model()
        let canaries = Canaries()
        let tracker = SingleArmedTracking()
        let shapes = (0..<2).map { _ in Model() }
        for index in 0..<Self.repetitions {
            let canary = canaries.make()
            // Each run walks another shape (a window opened, a pane mounted) while nothing it read changed.
            _ = tracker.track(shape: [ObjectIdentifier(shapes[index % 2])], { model.value }) { canary.touch() }
        }
        print("single armed tracking: \(tracker.armings) armings over new shapes, \(canaries.count) still registered")
        #expect(tracker.armings == Self.repetitions)
        #expect(canaries.count == 1, "\(canaries.count) registrations armed over a new shape are still in the registrar")
        #expect(tracker.armedRegistrations == 1)
    }

    /// A stream whose consumer stops (a `break` drops the iterator) or whose task is cancelled leaves no registration:
    /// a stream per opened page or row, ended when it closes, left one in every registrar its last read touched.
    @Test func aStreamThatEndsLeavesNoRegistration() async {
        let model = Model()
        let count = CancellableTracking.Count()
        await CancellableTracking.Count.$current.withValue(count) {
            for index in 0..<Self.repetitions {
                let stream = ObservationStream({ model.value })
                if index.isMultiple(of: 2) {
                    let task = Task { @MainActor in
                        for await _ in stream { break }
                    }
                    await task.value
                } else {
                    let task = Task { @MainActor in
                        for await _ in stream {}
                    }
                    // Let it take its first value and wait for a change, then end it.
                    for _ in 0..<4 { await Task.yield() }
                    task.cancel()
                    await task.value
                }
            }
        }
        print("observation stream: \(Self.repetitions) streams ended (half by break, half cancelled), \(count.live) registrations still live")
        #expect(count.live == 0, "\(count.live) registrations of ended streams are still live")
    }
}
