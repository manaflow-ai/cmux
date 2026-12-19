import CmuxNextCollab
import Foundation
import os

/// Thread-safe in-memory WebSocket connection used by `CollabContractTestServer` for deterministic live room tests.
nonisolated final class FakeRoomConnection: CollabSocketConnection {
    private enum FrameItem {
        case text(String)
        case closed(Int)
    }

    private struct BufferState {
        var queue: [FrameItem] = []
        var waiters: [CheckedContinuation<String, any Error>] = []
        var closedCode: Int?
    }

    // lint:allow lock -- test-only bounded FIFO buffer bridging synchronous server push to async receive().
    private let state = OSAllocatedUnfairLock(initialState: BufferState())
    private let onSend: @Sendable (String) async -> Void
    private let onClose: @Sendable () async -> Void

    init(
        onSend: @escaping @Sendable (String) async -> Void,
        onClose: @escaping @Sendable () async -> Void
    ) {
        self.onSend = onSend
        self.onClose = onClose
    }

    func push(_ text: String) {
        let waiter: CheckedContinuation<String, any Error>? = state.withLock { buf in
            guard buf.closedCode == nil else { return nil }
            if !buf.waiters.isEmpty {
                return buf.waiters.removeFirst()
            }
            buf.queue.append(.text(text))
            return nil
        }
        waiter?.resume(returning: text)
    }

    func failWithClose(code: Int) {
        let waiters: [CheckedContinuation<String, any Error>] = state.withLock { buf in
            guard buf.closedCode == nil else { return [] }
            buf.closedCode = code
            if buf.queue.isEmpty {
                let pending = buf.waiters
                buf.waiters.removeAll()
                return pending
            }
            buf.queue.append(.closed(code))
            return []
        }
        for waiter in waiters {
            waiter.resume(throwing: CollabSocketClosed(code: code))
        }
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            enum Immediate { case text(String), close(Int), wait }
            let action: Immediate = state.withLock { buf in
                if !buf.queue.isEmpty {
                    switch buf.queue.removeFirst() {
                    case let .text(text): return .text(text)
                    case let .closed(code): return .close(code)
                    }
                }
                if let code = buf.closedCode {
                    return .close(code)
                }
                buf.waiters.append(cont)
                return .wait
            }
            switch action {
            case let .text(text): cont.resume(returning: text)
            case let .close(code): cont.resume(throwing: CollabSocketClosed(code: code))
            case .wait: break
            }
        }
    }

    func send(_ text: String) async throws {
        let isClosed = state.withLock { $0.closedCode != nil }
        guard !isClosed else { throw CollabSocketClosed(code: 1006) }
        await onSend(text)
    }

    func close() {
        failWithClose(code: 1000)
        // task-owner: test cleanup notification to in-memory server actor
        Task { await onClose() }
    }
}
