@testable import CmuxNextCompat
import Observation
import Testing

/// `ObservedMap` observes one key at a time through one registrar (hang-watch 9d86377841: a sidebar row that read
/// many keys held an object, a registrar and a lock per key, and its map waited on the allocator's lock).
@MainActor
@Suite struct ObservedMapTests {
    @MainActor final class Fired { var count = 0 }

    /// Tracks `read` once; the count rises when the tracking fires.
    private func track(_ fired: Fired, _ read: @escaping @MainActor () -> Void) {
        withObservationTracking { read() } onChange: { MainActor.assumeIsolated { fired.count += 1 } }
    }

    @Test func aReaderOfOneKeyHearsThatKeyOnly() {
        let map = ObservedMap<String, Int>()
        map["a"] = 1
        map["b"] = 1
        let fired = Fired()
        track(fired) { _ = map["a"] }
        map["b"] = 2
        #expect(fired.count == 0, "another key's write wakes nobody who read `a`")
        map["a"] = 1
        #expect(fired.count == 0, "an equal write wakes nobody")
        map["a"] = 2
        #expect(fired.count == 1)
    }

    @Test func aReaderBeforeTheFirstValueHearsIt() {
        let map = ObservedMap<String, Int>()
        let fired = Fired()
        track(fired) { _ = map["late"] }
        map["late"] = 1
        #expect(fired.count == 1)
    }

    @Test func aReaderOfARemovedKeyHearsTheRemovalAndTheReturn() {
        let map = ObservedMap<String, Int>()
        map["k"] = 1
        let fired = Fired()
        track(fired) { _ = map["k"] }
        map.removeSlot(forKey: "k")
        #expect(fired.count == 1, "the removal wakes the reader once")
        track(fired) { _ = map["k"] }
        map.compact { _ in false }
        #expect(fired.count == 1, "compacting a key with no value wakes nobody")
        map["k"] = 3
        #expect(fired.count == 2, "the key coming back after its removal wakes its reader")
    }

    @Test func keysAndEntriesObserveTheKeySetAndTheValuesTheyRead() {
        let map = ObservedMap<String, Int>()
        map["a"] = 1
        let keysFired = Fired(), entriesFired = Fired()
        track(keysFired) { _ = map.keys }
        track(entriesFired) { _ = map.entries }
        map["a"] = 2
        #expect(keysFired.count == 0, "a value change keeps the key set")
        #expect(entriesFired.count == 1, "entries read every value")
        map["b"] = 1
        #expect(keysFired.count == 1)
        #expect(map.entries.map(\.key).sorted() == ["a", "b"])
        #expect(map.removeValue(forKey: "a") == 2)
        #expect(map.keys == ["b"])
    }

    /// The hang's shape: one tracking over many keys of several maps. A write of one key wakes it once; the reads made
    /// no storage, so a long session's reads of closed tabs' keys keep nothing either.
    @Test func aTrackingOverManyKeysIsWokenOnceAndItsReadsKeepNothing() {
        let maps = (0..<10).map { _ in ObservedMap<String, Bool>() }
        let keys = (0..<500).map { "tab-\($0)" }
        maps[3]["tab-7"] = true
        let fired = Fired()
        track(fired) { for map in maps { for key in keys { _ = map[key] } } }
        maps[9]["tab-499"] = true
        maps[3]["tab-7"] = false
        #expect(fired.count == 1)
        #expect(maps.map(\.storedKeyCount) == [0, 0, 0, 1, 0, 0, 0, 0, 0, 1], "a read of an absent key stores no value")
    }

    /// A key path is made once per key and dropped with the key, so a long session's closed tabs leave none behind.
    @Test func removalAndCompactionDropTheKeysPaths() {
        let map = ObservedMap<String, Int>()
        for i in 0..<100 { map["tab-\(i)"] = i }
        for i in 0..<100 { _ = map["tab-\(i)"] }
        #expect(map.slotCount == 100)
        map.removeSlot(forKey: "tab-0")
        #expect(map.slotCount == 99)
        map.compact { $0 == "tab-1" }
        #expect(map.slotCount == 1)
        #expect(map.storedKeyCount == 1)
    }
}
