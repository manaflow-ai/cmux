@testable import CmuxNextFocus
import Foundation
import Testing

nonisolated struct FocusReducerReuseTests {
    private nonisolated struct Payload: Codable, Equatable, Sendable {
        var index: Int
        var label: String
    }

    @Test func repeatedTypeAheadAndCheckpointDecodesReuseThreadLocalCoders() throws {
        var queue = TypeAheadQueue()
        let start = ContinuousClock.now
        for step in 0..<20 {
            queue.append("k", surface: "surface-1", now: start + .milliseconds(step))
        }
        #expect(queue.take(surface: "surface-1", now: start + .milliseconds(50)) == String(repeating: "k", count: 20))

        let checkpoint = FocusCheckpoint(json: #"{"browserFocusMode":["pane-1"]}"#)
        #expect(checkpoint.saved?.browserFocusMode == ["pane-1"])
        #expect(checkpoint.saved?.browserFocusMode == ["pane-1"])
    }

    @Test func concurrentEncodeAndDecodeStayThreadSafe() async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for idx in 0..<16 {
                group.addTask {
                    for iter in 0..<25 {
                        let sample = Payload(index: idx * 100 + iter, label: "item-\(idx)-\(iter)")
                        let encoded = try FocusReducer.encode(sample)
                        let decoded = try FocusReducer.decode(Payload.self, from: encoded)
                        if decoded != sample { return false }
                    }
                    return true
                }
            }
            for try await ok in group {
                #expect(ok)
            }
        }
    }
}
