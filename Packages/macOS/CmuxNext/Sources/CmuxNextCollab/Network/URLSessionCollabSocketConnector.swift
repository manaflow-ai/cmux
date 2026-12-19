import CmuxEgress
public import Foundation
import os

/// Live `URLSessionWebSocketTask` connector routed through `CmuxEgress`.
public nonisolated final class URLSessionCollabSocketConnector: CollabSocketConnector {
    private let client: CollabHTTPClient
    private let session: URLSession

    /// Creates a gated WebSocket connector backed by `client`.
    public init(client: CollabHTTPClient, idleTimeout: TimeInterval = 120) {
        self.client = client
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = idleTimeout
        session = CmuxEgress.session(site: "CmuxNextCollab.WebSocket", configuration: configuration)
    }

    /// Performs an authenticated WebSocket upgrade for a legacy v1 workspace-channel room.
    public func connect(workspaceID: String, channelID: String, afterSeq: Int64) async throws -> any CollabSocketConnection {
        try await connect(target: .legacyChannel(workspaceID: workspaceID, channelID: channelID), afterSeq: afterSeq)
    }

    /// Performs an authenticated WebSocket upgrade for either a Section 9 project-thread room or a legacy v1 channel room.
    public func connect(target: CollabRoomTarget, afterSeq: Int64) async throws -> any CollabSocketConnection {
        let request: URLRequest
        switch target {
        case let .projectThread(projectID, channelID, threadID, workspaceID):
            request = try await client.projectThreadWebSocketUpgradeRequest(
                projectID: projectID,
                channelID: channelID,
                threadID: threadID,
                workspaceID: workspaceID,
                after: afterSeq > 0 ? afterSeq : nil
            )
        case let .legacyChannel(workspaceID, channelID):
            request = try await client.webSocketUpgradeRequest(
                workspaceID: workspaceID,
                channelID: channelID,
                after: afterSeq > 0 ? afterSeq : nil
            )
        }
        let task = CmuxEgress.websocket(session, with: request, site: "CmuxNextCollab.WebSocket")
        task.maximumMessageSize = CollabPrivacyGuard.maxWebSocketFrameBytes
        return try await Self.open(task)
    }

    private static func open(_ task: URLSessionWebSocketTask) async throws -> TaskConnection {
        task.resume()
        let first = FirstReceive(task)
        do {
            try await upgraded(task, first: first)
        } catch {
            let status = (task.response as? HTTPURLResponse)?.statusCode
            task.cancel(with: .goingAway, reason: nil)
            if let status, status != 101 {
                throw CollabError.server(status: status, code: nil, rawCode: nil, message: "WebSocket upgrade denied (\(status)).")
            }
            throw error
        }
        return TaskConnection(task: task, first: first)
    }

    private static func upgraded(_ task: URLSessionWebSocketTask, first: FirstReceive) async throws {
        // lint:allow lock -- URLSession callbacks are synchronous; atomic flag ensures one continuation resume.
        let resumed = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                let finish: @Sendable ((any Error)?) -> Void = { error in
                    guard resumed.withLock({ let ok = !$0; $0 = true; return ok }) else { return }
                    if let error { done.resume(throwing: error) } else { done.resume() }
                }
                task.sendPing(pongReceiveHandler: finish)
                first.whenArrived { outcome in
                    if case let .failure(error) = outcome { finish(error) } else { finish(nil) }
                }
            }
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    private final class FirstReceive: Sendable {
        typealias Outcome = Result<URLSessionWebSocketTask.Message, any Error>

        private enum State {
            case waiting([@Sendable (Outcome) -> Void])
            case arrived(Outcome)
            case taken
        }

        // lint:allow lock -- URLSession's receive callback is synchronous; guards first-frame handoff.
        private let state = OSAllocatedUnfairLock<State>(initialState: .waiting([]))

        init(_ task: URLSessionWebSocketTask) {
            task.receive { [state] outcome in
                let waiters = state.withLock { current -> [@Sendable (Outcome) -> Void] in
                    guard case let .waiting(waiters) = current else { return [] }
                    current = .arrived(outcome)
                    return waiters
                }
                for waiter in waiters { waiter(outcome) }
            }
        }

        func whenArrived(_ handler: @escaping @Sendable (Outcome) -> Void) {
            let ready = state.withLock { current -> Outcome? in
                switch current {
                case var .waiting(waiters):
                    waiters.append(handler)
                    current = .waiting(waiters)
                    return nil
                case let .arrived(outcome): return outcome
                case .taken: return nil
                }
            }
            if let ready { handler(ready) }
        }

        func take() async throws -> URLSessionWebSocketTask.Message? {
            if state.withLock({ if case .taken = $0 { true } else { false } }) { return nil }
            let outcome = await withCheckedContinuation { (cont: CheckedContinuation<Outcome, Never>) in
                whenArrived { cont.resume(returning: $0) }
            }
            state.withLock { $0 = .taken }
            return try outcome.get()
        }
    }

    private struct TaskConnection: CollabSocketConnection {
        let task: URLSessionWebSocketTask
        let first: FirstReceive?

        func receive() async throws -> String {
            let message: URLSessionWebSocketTask.Message
            do {
                if let initial = try await first?.take() { message = initial } else { message = try await task.receive() }
            } catch {
                if task.closeCode != .invalid {
                    throw CollabSocketClosed(code: task.closeCode.rawValue)
                }
                throw error
            }
            switch message {
            case let .string(text): return text
            case let .data(data): return String(decoding: data, as: UTF8.self)
            @unknown default: return ""
            }
        }

        func send(_ text: String) async throws {
            try await task.send(.string(text))
        }

        func close() {
            task.cancel(with: .normalClosure, reason: nil)
        }
    }
}
