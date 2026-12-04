import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "connectivity-upload")

/// Batches sanitized connectivity events (`dial_ok`, `dial_fail`, `link_drop`,
/// `short_lived_drop`, `roam`, `probe_timeout`, `standby_promote`, `signaling_drop`,
/// `acpmux_recover`) and posts them privately to `POST /v1/me/connectivity/events`
/// so the signed-in account's Connection Health dashboard tracks real health over time.
@MainActor
final class ConnectivityEventUploader {
    private let send: @Sendable ([LiveAPI.ConnectivityEventInput]) async throws -> Void
    private let clock: any Clock<Duration>
    private let enabled: Bool
    private var buffer: [LiveAPI.ConnectivityEventInput] = []
    private var flushTask: Task<Void, Never>?
    private var flushing = false
    private var stopped = false
    private var unsupported = false

    static let maxBatchSize = 32
    static let maxBuffered = 64
    static let normalDelay: Duration = .seconds(15)
    static let urgentDelay: Duration = .seconds(2)

    init(enabled: Bool, clock: any Clock<Duration> = ContinuousClock(),
         send: @escaping @Sendable ([LiveAPI.ConnectivityEventInput]) async throws -> Void) {
        self.enabled = enabled
        self.clock = clock
        self.send = send
    }

    func record(_ event: LinkController.AccountEvent) {
        guard enabled, !stopped, !unsupported else { return }
        let input = LiveAPI.ConnectivityEventInput(
            ts: Int64(Date().timeIntervalSince1970 * 1000),
            kind: event.kind,
            macDeviceId: event.macDeviceId,
            transport: event.transport,
            path: event.path,
            setupMs: event.setupMs,
            rttMs: event.rttMs,
            durationMs: event.durationMs,
            reasonCode: event.reasonCode,
            detail: event.detail.map { String($0.prefix(120)) }
        )
        enqueue(input, urgent: event.kind != "dial_ok")
    }

    func record(kind: String, macDeviceId: String? = nil, reasonCode: String? = nil, detail: String? = nil) {
        guard enabled, !stopped, !unsupported else { return }
        let input = LiveAPI.ConnectivityEventInput(
            ts: Int64(Date().timeIntervalSince1970 * 1000),
            kind: kind,
            macDeviceId: macDeviceId,
            reasonCode: reasonCode,
            detail: detail.map { String($0.prefix(120)) }
        )
        enqueue(input, urgent: true)
    }

    private func enqueue(_ input: LiveAPI.ConnectivityEventInput, urgent: Bool) {
        buffer.append(input)
        if buffer.count > Self.maxBuffered {
            buffer.removeFirst(buffer.count - Self.maxBuffered)
        }
        if buffer.count >= Self.maxBatchSize {
            flushNow()
            return
        }
        scheduleFlush(delay: urgent ? Self.urgentDelay : Self.normalDelay)
    }

    private func scheduleFlush(delay: Duration) {
        flushTask?.cancel()
        let clock = clock
        flushTask = Task { [weak self] in
            do { try await clock.sleep(for: delay) } catch { return }
            self?.flushNow()
        }
    }

    func flushNow() {
        guard enabled, !stopped, !unsupported, !flushing, !buffer.isEmpty else { return }
        flushTask?.cancel()
        flushTask = nil
        flushing = true
        let count = min(buffer.count, Self.maxBatchSize)
        let batch = Array(buffer.prefix(count))
        buffer.removeFirst(count)
        let send = send
        Task { [weak self] in
            do {
                try await send(batch)
            } catch let failure as LiveAPI.Failure where failure.status == 404 {
                self?.unsupported = true
                self?.buffer.removeAll()
            } catch {
                log.debug("connectivity events upload deferred: \(String(describing: error), privacy: .public)")
                if let self, !self.stopped, !self.unsupported {
                    let restored = batch + self.buffer
                    self.buffer = Array(restored.suffix(Self.maxBuffered))
                }
            }
            guard let self else { return }
            self.flushing = false
            if !self.stopped, !self.unsupported, !self.buffer.isEmpty {
                self.scheduleFlush(delay: Self.normalDelay)
            }
        }
    }

    func stop() {
        stopped = true
        flushTask?.cancel()
        flushTask = nil
        buffer.removeAll()
    }
}
