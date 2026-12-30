import CmuxNextCompat
import Testing

struct LRUCacheTests {
    @Test func lruEvictionDropsLeastRecentlyUsedAndTouchPromotesEntry() {
        var cache = LRUCache<String, Int>(capacity: 3)
        cache.set(1, for: "a")
        cache.set(2, for: "b")
        cache.set(3, for: "c")
        #expect(cache.count == 3)

        // Touching "a" promotes it to most-recently-used; "b" becomes LRU.
        let touchedA = cache.value(for: "a")
        #expect(touchedA == 1)
        // peek must not promote "b".
        #expect(cache.peek("b") == 2)

        cache.set(4, for: "d")
        #expect(cache.count == 3)
        #expect(cache.peek("b") == nil)
        #expect(cache.peek("a") == 1)
        #expect(cache.peek("c") == 3)
        #expect(cache.peek("d") == 4)
    }

    @Test func updatingExistingKeyPromotesWithoutEvicting() {
        var cache = LRUCache<String, Int>(capacity: 2)
        cache.set(1, for: "a")
        cache.set(2, for: "b")
        cache.set(10, for: "a")
        #expect(cache.count == 2)

        // "b" is now LRU and gets evicted when "c" is inserted.
        cache.set(3, for: "c")
        #expect(cache.count == 2)
        #expect(cache.peek("b") == nil)
        #expect(cache.peek("a") == 10)
        #expect(cache.peek("c") == 3)
    }

    @Test func capacityOneAndRemoveValueMaintainListIntegrity() {
        var single = LRUCache<Int, String>(capacity: 1)
        single.set("one", for: 1)
        let value1 = single.value(for: 1)
        #expect(value1 == "one")
        single.set("two", for: 2)
        #expect(single.count == 1)
        #expect(single.peek(1) == nil)
        #expect(single.peek(2) == "two")
        let removed2 = single.removeValue(forKey: 2)
        #expect(removed2 == "two")
        #expect(single.count == 0)
        single.set("three", for: 3)
        let value3 = single.value(for: 3)
        #expect(value3 == "three")
    }

    @Test func removeAllWhereEvaluatesPredicateOncePerKeyAndPreservesOrder() {
        var cache = LRUCache<Int, Int>(capacity: 5)
        for i in 1...5 { cache.set(i * 10, for: i) }

        var calls = 0
        cache.removeAll { key in
            calls += 1
            return key.isMultiple(of: 2)
        }
        #expect(calls == 5)
        #expect(cache.count == 3)
        #expect(cache.peek(2) == nil)
        #expect(cache.peek(4) == nil)

        // Remaining order is 1 (LRU), 3, 5 (MRU). Adding 6, 7, 8 evicts 1 first.
        cache.set(60, for: 6)
        cache.set(70, for: 7)
        cache.set(80, for: 8)
        #expect(cache.count == 5)
        #expect(cache.peek(1) == nil)
        #expect(cache.peek(3) == 30)
        #expect(cache.peek(5) == 50)
        #expect(cache.peek(8) == 80)
    }
}
