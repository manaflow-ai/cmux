@testable import CmuxNextControl
import Testing

@Suite struct StackSymbolicatorMemoEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentResolvedFrames() {
        let memo = StackSymbolicator.Memo(capacity: 2)
        let keyA = StackSymbolicator.Memo.Key(address: 0x1000, returnAddress: false)
        let keyB = StackSymbolicator.Memo.Key(address: 0x2000, returnAddress: false)
        let keyC = StackSymbolicator.Memo.Key(address: 0x3000, returnAddress: false)

        memo.keep(HangFrame(address: 0x1000, image: "a", symbol: "fnA", offset: 0), for: keyA)
        memo.keep(HangFrame(address: 0x2000, image: "b", symbol: "fnB", offset: 0), for: keyB)
        #expect(memo.count == 2)
        #expect(memo.resolved == 2)

        // Inserting keyC evicts only keyA, keeping keyB resident.
        memo.keep(HangFrame(address: 0x3000, image: "c", symbol: "fnC", offset: 0), for: keyC)
        #expect(memo.count == 2)
        #expect(memo.frame(for: keyA) == nil)
        #expect(memo.frame(for: keyB)?.symbol == "fnB")
        #expect(memo.frame(for: keyC)?.symbol == "fnC")

        // Updating an existing key does not evict keyB.
        memo.keep(HangFrame(address: 0x3000, image: "c", symbol: "fnC2", offset: 4), for: keyC)
        #expect(memo.count == 2)
        #expect(memo.frame(for: keyB)?.symbol == "fnB")
        #expect(memo.frame(for: keyC)?.symbol == "fnC2")
    }
}
