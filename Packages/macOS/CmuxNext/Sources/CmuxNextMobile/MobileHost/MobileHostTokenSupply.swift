import CmuxNextWakeups
import Foundation

/// Each child has one token lookup in flight. A startup handoff and a need_token
/// event join it, and neither holds up reading other control requests.
actor MobileHostTokenSupply {
    private let fetch: @Sendable (Bool) async throws -> String
    private let send: @Sendable (String) -> Void
    private let failed: @Sendable (any Error) -> Void
    private var task: Task<Void, Never>?
    private var last: String?
    private var pendingForce = false
    private var stopped = false

    /// Minimum remaining JWT lifetime (seconds) required before handing a token to hostd
    /// (hostd rejects tokens with <= 60 s left, so requiring 90 s prevents an immediate reject loop).
    static let minimumRemainingSeconds: TimeInterval = 90
    private static let retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]

    init(fetch: @escaping @Sendable (Bool) async throws -> String,
         send: @escaping @Sendable (String) -> Void,
         failed: @escaping @Sendable (any Error) -> Void) {
        self.fetch = fetch
        self.send = send
        self.failed = failed
    }

    func request(force: Bool = false) {
        guard !stopped else { return }
        if task != nil {
            if force { pendingForce = true }
            return
        }
        // task-owner: one lookup per child; stop cancels it, and supply checks cancellation before sending.
        task = Task { await supply(force: force) }
    }

    func stop() {
        stopped = true
        pendingForce = false
        task?.cancel()
    }

    /// Returns false when `token` is a JWT whose `exp` is within `minimumRemainingSeconds`.
    static func isFresh(_ token: String, now: Date = Date(), minimumRemaining: TimeInterval = minimumRemainingSeconds) -> Bool {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return true }
        var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = base64.count % 4
        if rem > 0 { base64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: base64),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = object["exp"] as? TimeInterval
        else { return true }
        return exp - now.timeIntervalSince1970 > minimumRemaining
    }

    private func supply(force: Bool) async {
        var forceNext = force
        while !stopped, !Task.isCancelled {
            pendingForce = false
            do {
                let token = try await fetchFresh(force: forceNext)
                guard !stopped, !Task.isCancelled else { break }
                last = token
                send(token)
            } catch {
                if !stopped, !Task.isCancelled { failed(error) }
            }
            guard pendingForce, !stopped, !Task.isCancelled else { break }
            forceNext = true
        }
        task = nil
    }

    private func fetchFresh(force: Bool) async throws -> String {
        for attempt in 0...Self.retryDelays.count {
            do {
                var token = try await fetch(force)
                guard !stopped, !Task.isCancelled else { throw CancellationError() }
                if !force, token == last || !Self.isFresh(token) {
                    token = try await fetch(true)
                }
                return token
            } catch {
                guard !stopped, !Task.isCancelled, attempt < Self.retryDelays.count else { throw error }
                let wait = Self.retryDelays[attempt]
                var backoff = Backoff(initial: wait, maximum: wait, jitter: 0)
                // concurrency-allow: Backoff.wait is an async sleep after a failure (transient token refresh), not a blocking wait.
                try await backoff.wait(owner: "iphone-host.token-refresh", clock: ContinuousClock())
            }
        }
        throw CancellationError()
    }
}
