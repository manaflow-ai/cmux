@testable import CmuxNextControl
import Foundation
import Testing

/// A hang sample resolves each distinct frame once (cmux#74402): on a Mac at 100% CPU the hang
/// recorder's symbol queue spent half a core in `dladdr`, resolving the same parked-thread frames for
/// every one of ~100 threads, again for every hang. Resolution is counted, not timed, so the test is
/// as steady on a loaded CI runner as on an idle Mac.
struct StackSymbolicatorMemoTests {
    /// This thread's real return addresses: frames `dladdr` resolves in this test process.
    private static func stack() -> [UInt] {
        Thread.callStackReturnAddresses.map { $0.uintValue }
    }

    @Test func aHangOfManyThreadsInTheSameFramesResolvesEachFrameOnce() {
        let stack = Self.stack()
        let threads = Array(repeating: stack, count: 100)
        let symbolicator = StackSymbolicator()
        let memo = StackSymbolicator.Memo()
        let plain = threads.map { symbolicator.frames(for: $0) }
        let memoized = threads.map { symbolicator.frames(for: $0, memo: memo) }
        #expect(memoized == plain)
        // One resolution per distinct frame, not one per frame of every thread.
        #expect(memo.resolved == Set(stack.enumerated().map { "\($0.offset == 0)-\($0.element)" }).count)
        #expect(memo.resolved <= stack.count)
    }

    @Test func theNextHangReusesTheLastOnesFrames() {
        let stack = Self.stack()
        let symbolicator = StackSymbolicator()
        let memo = StackSymbolicator.Memo()
        _ = symbolicator.frames(for: stack, memo: memo)
        let first = memo.resolved
        for _ in 0..<20 { _ = symbolicator.frames(for: stack, memo: memo) }
        #expect(memo.resolved == first)
    }

    @Test func aReturnAddressAndAFirstFrameAtOneAddressStayApart() {
        let address = Self.stack()[1]
        let symbolicator = StackSymbolicator()
        let memo = StackSymbolicator.Memo()
        let asFirst = symbolicator.frames(for: [address], memo: memo)
        let asReturn = symbolicator.frames(for: [0, address], memo: memo)
        #expect(asFirst == symbolicator.frames(for: [address]))
        #expect(asReturn == symbolicator.frames(for: [0, address]))
    }

    @Test func theMemoStaysBounded() {
        let memo = StackSymbolicator.Memo(capacity: 4)
        let symbolicator = StackSymbolicator()
        let stack = Self.stack()
        for address in stack { _ = symbolicator.frames(for: [address], memo: memo) }
        #expect(memo.count <= 4)
    }
}
