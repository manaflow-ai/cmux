@testable import CmuxNextCompat
import Testing

/// `ObservedMap` observes one cell per key, a class that is not generic. As an `@Observable` generic class it made a
/// key path at run time on every read (10% of a busy main thread at 1,200 workspaces). The wakes stay as they were:
/// a write wakes the readers of its key (and of every entry) only, a reader of a key with no value hears its first
/// one, a reader of the key set hears an add and a remove, and an equal write wakes nobody. Each reader is a
/// `SingleArmedTracking`, so each wake is counted in `ObservationWakes`; every count is the same at 200 and 1,200 keys.
@MainActor
struct ObservedMapWakesTests {
    /// One observer of one read: armed again before each step, so a reader woken by a step reads again (as a
    /// sidebar row maps again) before the next one.
    private final class Reader {
        let tracking = SingleArmedTracking()
        let read: () -> Void
        init(_ read: @escaping () -> Void) { self.read = read }
        func arm() { tracking.track(shape: [], read, onChange: {}) }
    }

    /// The trackings `change` wakes.
    private func wakes(_ change: () -> Void) -> Int {
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { change() }
        return wakes.count
    }

    @Test(arguments: [200, 1_200])
    func aWriteWakesOnlyTheReadersOfWhatItChanged(_ size: Int) {
        let map = ObservedMap<String, String>()
        let keys = (0..<size).map { "key-\($0)" }
        for key in keys { map[key] = "a" }
        let readers = keys.map { key in Reader { _ = map[key] } } + [
            Reader { _ = map["absent"] },
            Reader { _ = map.keys },
            Reader { _ = map.entries },
        ]
        func step(_ change: () -> Void) -> Int {
            for reader in readers { reader.arm() }
            return wakes(change)
        }
        let newValue = step { map["key-1"] = "b" }
        #expect(newValue == 2, "a new value of one key: its reader and the reader of every entry")
        // No reader relies on a wake for an equal value: the map never woke for one (its first version compared on
        // write), and the one owner that needs a wake for a write it repeats counts it in the value (`TabMirrors`).
        let equalValue = step { map["key-1"] = "b" }
        #expect(equalValue == 0, "an equal value wakes nobody")
        let firstValue = step { map["absent"] = "here" }
        #expect(firstValue == 3, "a key's first value: its reader, the key set's and every entry's")
        let removal = step { map["absent"] = nil }
        #expect(removal == 3, "a removal: the key's reader, the key set's and every entry's")
        let removalOfNothing = step { map["never-read"] = nil }
        #expect(removalOfNothing == 0, "a removal of a key with no value changes nothing")
        let comesBack = step { map["absent"] = "back" }
        #expect(comesBack == 3, "a removed key that comes back wakes the reader that read it again")
        #expect(map["absent"] == "back" && map["key-1"] == "b" && map.keys.count == size + 1)
    }

    /// A key's cell lives while a reader can wait on it: from the key's first read or write until its value goes
    /// (its readers are woken first, and a woken reader that reads again makes a new one), or for a key read while it
    /// had no value, until `compact` or `removeSlot`. So write-only keys leave no cell behind.
    @Test func aRemovedKeyLeavesNoCell() {
        let map = ObservedMap<String, String>()
        for index in 0..<1_000 { map["tab-\(index)"] = "page" }
        #expect(map.slotCount == 1_000)
        for index in 0..<1_000 { map["tab-\(index)"] = nil }
        #expect(map.slotCount == 0, "removed keys kept their cells")

        let waiting = Reader { _ = map["waiting"] }
        waiting.arm()
        #expect(map.slotCount == 1, "a read of a key with no value made no cell for its reader")
        let firstValue = wakes { map["waiting"] = "here" }
        #expect(firstValue == 1, "the reader of a key with no value did not hear its first value")
        waiting.arm()
        let removal = wakes { map["waiting"] = nil }
        #expect(removal == 1, "the reader of a key did not hear its removal")
        #expect(map.slotCount == 0)
        waiting.arm()
        let comesBack = wakes { map["waiting"] = "again" }
        #expect(comesBack == 1, "the reader did not hear the removed key come back")
        map.removeSlot(forKey: "waiting")
        #expect(map.slotCount == 0 && map.keys.isEmpty)
    }
}
