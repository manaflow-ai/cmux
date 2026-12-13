import CmuxTelemetryUplink
import Foundation

/// Samples the process while the app is in the foreground, and only then: the loop starts when
/// the app becomes visible and is cancelled when it leaves, so nothing runs in the background and
/// no background mode is needed. One sample every 30 s is a few system calls, off every hot path.
@MainActor
public final class ResourceSampler {
    public static let interval: Duration = .seconds(30)

    private var aggregator = ResourceWindowAggregator()
    private let probe: @MainActor () -> ResourceSample
    private let now: @MainActor () -> Date
    private let submit: @MainActor (TelemetryRecord) -> Void
    private let heartbeat: @MainActor (_ foreground: Bool) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private var loop: Task<Void, Never>?

    /// - Parameters:
    ///   - probe: reads the process now.
    ///   - heartbeat: told on each foreground tick and each transition, so the sentinel's last-alive time follows.
    ///   - sleep: the wait between ticks (tests drive it by hand).
    public init(
        probe: @escaping @MainActor () -> ResourceSample,
        now: @escaping @MainActor () -> Date = { Date() },
        submit: @escaping @MainActor (TelemetryRecord) -> Void,
        heartbeat: @escaping @MainActor (_ foreground: Bool) -> Void = { _ in },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.probe = probe
        self.now = now
        self.submit = submit
        self.heartbeat = heartbeat
        self.sleep = sleep
    }

    public var isSampling: Bool { loop != nil }

    /// The app became visible. A second call while sampling does nothing.
    public func foregroundBegan() {
        guard loop == nil else { return }
        aggregator.enterForeground(probe())
        heartbeat(true)
        loop = Task { [weak self, sleep] in
            while !Task.isCancelled {
                do { try await sleep(Self.interval) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    /// The app left the screen: stop sampling, and send the window if it holds enough.
    public func backgroundBegan() {
        guard let running = loop else { return }
        running.cancel()
        loop = nil
        if let record = aggregator.enterBackground(probe(), now: now()) { submit(record) }
        heartbeat(false)
    }

    /// One foreground tick (the loop calls this; tests call it directly).
    public func tick() {
        guard loop != nil else { return }
        if let record = aggregator.tick(probe(), now: now()) { submit(record) }
        heartbeat(true)
    }
}
