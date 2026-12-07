@testable import CmuxNextCompat
import Observation
import Testing

/// A sparse `ObservedMap`: reads of keys with no value make no slot (NIGHTLY a4a8e83: every tab's
/// title read `SubagentTabTitles`, 152 ms of `_AccessList.addAccess` on the main thread), yet a
/// reader of an absent key still hears it get a value, and a reader of a present key hears only it.
@MainActor
struct ObservedMapSparseTests {
    nonisolated final class Flag: @unchecked Sendable { var fired = false }

    private func observe(_ read: @escaping () -> Void) -> Flag {
        let flag = Flag()
        withObservationTracking(read, onChange: { flag.fired = true })
        return flag
    }

    @Test func readsOfAbsentKeysMakeNoSlot() {
        let map = ObservedMap<String, String>(sparse: true)
        for i in 0..<5000 { _ = map["tab-\(i)"]; _ = map.value(of: "tab-\(i)"); _ = map["tab-\(i)", default: ""] }
        #expect(map.slotCount == 0)
        let dense = ObservedMap<String, String>()
        for i in 0..<10 { _ = dense["tab-\(i)"] }
        #expect(dense.slotCount == 10)
    }

    @Test func readerOfAbsentKeyHearsItsFirstValue() {
        let map = ObservedMap<String, String>(sparse: true)
        let flag = observe { _ = map["a"] }
        map["a"] = "Explore"
        #expect(flag.fired)
        #expect(map["a"] == "Explore")
    }

    @Test func readerOfPresentKeyHearsOnlyItsKey() {
        let map = ObservedMap<String, String>(sparse: true)
        map["a"] = "one"
        map["b"] = "two"
        let flag = observe { _ = map["a"] }
        map["b"] = "three" // another key's value: not this reader's
        #expect(!flag.fired)
        map["a"] = "one" // the same value: nobody
        #expect(!flag.fired)
        map["a"] = "four"
        #expect(flag.fired)
    }

    @Test func removedKeyKeepsItsSlotForItsReaders() {
        let map = ObservedMap<String, String>(sparse: true)
        map["a"] = "one"
        map["a"] = nil
        let flag = observe { _ = map["a"] }
        map["a"] = "back"
        #expect(flag.fired)
    }

    @Test func insertingUnrelatedKeyWakesOnlyItsSparseBucketNotAllAbsentReaders() {
        let map = ObservedMap<String, String>(sparse: true)
        let flags = (0..<512).map { i in observe { _ = map["absent-\(i)"] } }
        #expect(map.slotCount == 0)
        map["brand-new-key"] = "active"
        let woken = flags.filter(\.fired).count
        // 256-bucket sharding wakes ~2 of 512 unrelated absent readers instead of all 512.
        #expect(woken < 20, "expected sharded sparse wake (<20), got \(woken) of 512")
    }
}
