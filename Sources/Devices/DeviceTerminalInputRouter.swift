import CmuxTerminal
import Foundation

/// Delivers keystrokes from a manual-mirror Ghostty surface to another Mac's
/// terminal in order, one `mobile.terminal.input` request at a time.
///
/// Ghostty's I/O thread hands input to `enqueue` off the main actor; the router
/// serializes it into a queue the main-actor drain reads. Bytes that arrive
/// while a request is in flight are coalesced into the next request, so fast
/// typing over a slow link costs one round trip per burst, not per key.
final class DeviceTerminalInputRouter: @unchecked Sendable {
    enum InputError: Error, LocalizedError {
        case queueFull
        case invalidEncoding

        var errorDescription: String? {
            switch self {
            case .queueFull:
                return String(localized: "devices.input.queueFull", defaultValue: "Some terminal input was not sent because the connection could not keep up. Wait and try again.")
            case .invalidEncoding:
                return String(localized: "devices.input.invalidEncoding", defaultValue: "Some terminal input was not sent because this Mac requires UTF-8 text.")
            }
        }
    }

    // @unchecked Sendable: mutable input and task state are only touched under
    // `queue`; callers cross the boundary with immutable Data values.
    private let queue = DispatchQueue(label: "dev.cmux.devices.terminal-input", qos: .userInitiated)
    private var pending = Data()
    private var draining = false
    private var drainTask: Task<Void, Never>?
    private var drainGeneration: UInt64 = 0
    private var invalidated = false
    private var enabled = true
    private var replyFilter = TerminalMirrorReplyFilter()
    private var replyFlushTask: Task<Void, Never>?
    private var replyFlushGeneration: UInt64 = 0
    private let pendingByteLimit = 256 * 1024
    private static let replyFlushDelay: Duration = .milliseconds(25)
    private let send: @Sendable (Data) async throws -> Void
    private let onFailure: @Sendable (any Error) -> Void

    init(
        send: @escaping @Sendable (Data) async throws -> Void,
        onFailure: @escaping @Sendable (any Error) -> Void
    ) {
        self.send = send
        self.onFailure = onFailure
    }

    /// Safe from Ghostty's I/O thread. Named keys never reach the host: with no
    /// key-name resolver installed, Ghostty encodes every key to bytes itself.
    /// The mirror's own query replies and focus reports never reach it either:
    /// the host terminal already answered those queries and owns focus.
    func enqueue(_ input: TerminalManualInput) {
        guard case .bytes(let written) = input else { return }
        queue.async { [self] in
            guard !invalidated, enabled else { return }
            let data = replyFilter.append(written)
            scheduleReplyFilterFlush()
            enqueuePending(data)
        }
    }

    /// Drops unsent keystrokes at disconnect; they must never replay after reconnecting.
    func setEnabled(_ enabled: Bool) {
        queue.async { [self] in
            self.enabled = enabled
            if !enabled {
                pending.removeAll()
                replyFilter.discard()
                replyFlushGeneration &+= 1
                replyFlushTask?.cancel()
                replyFlushTask = nil
                drainGeneration &+= 1
                drainTask?.cancel()
                drainTask = nil
                draining = false
            }
        }
    }

    func invalidate() {
        queue.async { [self] in
            invalidated = true
            pending.removeAll()
            replyFilter.discard()
            replyFlushGeneration &+= 1
            replyFlushTask?.cancel()
            replyFlushTask = nil
            drainGeneration &+= 1
            drainTask?.cancel()
            drainTask = nil
            draining = false
        }
    }

    private func enqueuePending(_ data: Data) {
        guard !data.isEmpty else { return }
        guard pending.count + data.count <= pendingByteLimit else {
            onFailure(InputError.queueFull)
            return
        }
        pending.append(data)
        guard !draining else { return }
        draining = true
        let generation = drainGeneration
        drainTask = Task { await self.drain(generation: generation) }
    }

    private func scheduleReplyFilterFlush() {
        replyFlushTask?.cancel()
        replyFlushGeneration &+= 1
        let generation = replyFlushGeneration
        guard replyFilter.hasStandaloneEscape else {
            replyFlushTask = nil
            return
        }
        replyFlushTask = Task { [self] in
            do {
                try await Task.sleep(for: Self.replyFlushDelay)
            } catch {
                return
            }
            queue.async { [self] in
                guard generation == replyFlushGeneration, !invalidated, enabled else { return }
                replyFlushTask = nil
                enqueuePending(replyFilter.flush())
            }
        }
    }

    private func takePending(generation: UInt64) -> Data? {
        queue.sync {
            guard generation == drainGeneration else { return nil }
            guard !invalidated, enabled, !pending.isEmpty else {
                draining = false
                drainTask = nil
                return nil
            }
            let batch = pending
            pending = Data()
            return batch
        }
    }

    private func drain(generation: UInt64) async {
        while let batch = takePending(generation: generation) {
            do {
                try Task.checkCancellation()
                try await send(batch)
            } catch {
                if !Task.isCancelled { onFailure(error) }
                queue.sync {
                    guard generation == drainGeneration else { return }
                    pending.removeAll()
                    draining = false
                    drainTask = nil
                }
                return
            }
        }
    }
}
