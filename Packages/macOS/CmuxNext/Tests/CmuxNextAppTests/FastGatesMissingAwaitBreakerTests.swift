// DRAFT BREAKER, never to merge: proves cmux-next fast gates' compile-swift-tests job reds a test target that does
// not compile (the #67167 shape: an async call without `await`).
import XCTest

private func breakerAsyncValue() async -> Int { 1 }

final class FastGatesMissingAwaitBreakerTests: XCTestCase {
    func testMissingAwait() async {
        let value = breakerAsyncValue()
        XCTAssertEqual(value, 1)
    }
}
