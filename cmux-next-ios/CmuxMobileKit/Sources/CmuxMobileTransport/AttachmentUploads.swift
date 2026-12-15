import Foundation
import Observation

/// Where one composer attachment's upload to the Mac stands: what its chip draws
/// (``AttachmentUploads``). Both composers (the agent chat's and the terminal's) read it.
public enum AttachmentUploadPhase: Equatable, Sendable {
    /// Not sending bytes yet: behind other uploads, waiting for the Mac's link, or read from the
    /// photo library. The chip's ring turns without a fraction.
    case waiting
    /// Bytes on their way: `sent` of `total` taken by the link.
    case uploading(sent: Int, total: Int)
    /// On the Mac at `path`; nil for an attachment that goes inside the message (an image in the
    /// agent chat) and needs no upload.
    case done(path: String?)
    /// The Mac or the link refused it; the chip offers Retry.
    case failed(message: String)
    /// The person stopped it; the chip offers Retry.
    case cancelled

    /// The ring's fill, 0...1; nil while there is no fraction to show.
    public var fraction: Double? {
        guard case .uploading(let sent, let total) = self else { return nil }
        guard total > 0 else { return 1 }
        return min(1, max(0, Double(sent) / Double(total)))
    }

    public var isActive: Bool {
        switch self {
        case .waiting, .uploading: true
        case .done, .failed, .cancelled: false
        }
    }

    public var isDone: Bool { if case .done = self { true } else { false } }
}

/// One composer's attachment uploads, started as each attachment is added (as ChatGPT's
/// composer does), so a message goes as soon as Send is tapped instead of waiting then.
///
/// Each attachment uploads on its own task, at most ``maxConcurrent`` at a time, the others
/// ``AttachmentUploadPhase/waiting`` in the order they came. Progress is the link's own (the
/// bytes ``LinkUpload`` handed to a link that waits while its outbox is full), never a timer.
/// Send waits for ``blocksSend``: an upload still running, failed or cancelled holds it.
@MainActor
@Observable
public final class AttachmentUploads {
    /// Sends `payload` as `name` to the Mac, reports bytes through `progress`, and returns the
    /// file's path there. It may wait for the link to come back before it starts.
    public typealias Uploader = @MainActor (_ payload: LinkUpload.Payload, _ name: String,
                                            _ progress: @escaping LinkUpload.OnProgress) async throws -> String

    /// Each tracked attachment's phase, by its id.
    public private(set) var phases: [String: AttachmentUploadPhase] = [:]
    /// The uploads that run at once; the rest wait their turn.
    public let maxConcurrent: Int
    /// What sends one; nil: none can start (the attachment fails with ``offlineMessage``).
    @ObservationIgnored public var uploader: Uploader?
    /// Said on an attachment added with no ``uploader``.
    @ObservationIgnored public var offlineMessage = String(localized: "mobile.upload.offline", defaultValue: "Connect to your Mac to send this.", bundle: .module)

    private struct Job {
        var payload: LinkUpload.Payload
        var name: String
    }

    @ObservationIgnored private var jobs: [String: Job] = [:]
    /// Ids in the order they were added: the queue's order.
    @ObservationIgnored private var order: [String] = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    /// Moves on every start of an id: a late progress or result from an earlier start is dropped.
    @ObservationIgnored private var generation: [String: Int] = [:]

    public init(maxConcurrent: Int = 3, uploader: Uploader? = nil) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.uploader = uploader
    }

    public func phase(_ id: String) -> AttachmentUploadPhase? { phases[id] }

    /// The Mac path of a finished upload.
    public func path(_ id: String) -> String? {
        if case .done(let path)? = phases[id] { return path }
        return nil
    }

    /// Whether a send must wait: some attachment is uploading, waiting, failed or cancelled.
    public var blocksSend: Bool { phases.values.contains { !$0.isDone } }
    /// Whether some attachment is still on its way (not failed or cancelled).
    public var isUploading: Bool { phases.values.contains { $0.isActive } }

    /// Tracks `id` and starts sending `payload` (or queues it behind ``maxConcurrent``).
    /// An id already tracked is left as it is.
    public func add(id: String, payload: LinkUpload.Payload, name: String) {
        guard phases[id] == nil else { return }
        jobs[id] = Job(payload: payload, name: name)
        order.append(id)
        phases[id] = .waiting
        pump()
    }

    /// Tracks `id` as being prepared on the phone (a photo library read): it holds Send until
    /// ``add(id:payload:name:)``, ``markReady(_:)`` or ``fail(_:message:)``.
    public func prepare(id: String) {
        guard phases[id] == nil else { return }
        order.append(id)
        phases[id] = .waiting
    }

    /// Prepared and now sent: starts the upload of an id ``prepare(id:)`` held.
    public func start(id: String, payload: LinkUpload.Payload, name: String) {
        jobs[id] = Job(payload: payload, name: name)
        if !order.contains(id) { order.append(id) }
        // Stopped while it was read: it waits for Retry, which now has what to send.
        guard phases[id] != .cancelled else { return }
        phases[id] = .waiting
        pump()
    }

    /// Tracks `id` as ready with nothing to upload: it goes inside the message (`path` nil), or
    /// is on the Mac at `path` already (a returned draft's file).
    public func markReady(_ id: String, path: String? = nil) {
        if !order.contains(id) { order.append(id) }
        phases[id] = .done(path: path)
    }

    /// Marks `id` failed with `message` (a read on the phone that failed).
    public func fail(_ id: String, message: String) {
        if !order.contains(id) { order.append(id) }
        phases[id] = .failed(message: message)
    }

    /// Stops `id`'s upload; its chip offers Retry.
    public func cancel(_ id: String) {
        guard let phase = phases[id], phase.isActive else { return }
        stop(id)
        phases[id] = .cancelled
        pump()
    }

    /// Sends a failed or cancelled `id` again from its first byte (or where the Mac holds it).
    public func retry(_ id: String) {
        guard let phase = phases[id], !phase.isActive, !phase.isDone, jobs[id] != nil else { return }
        // Back of the queue, as a new attachment would be.
        order.removeAll { $0 == id }
        order.append(id)
        phases[id] = .waiting
        pump()
    }

    /// Forgets `id`, stopping its upload.
    public func remove(_ id: String) {
        stop(id)
        phases[id] = nil
        jobs[id] = nil
        generation[id] = nil
        order.removeAll { $0 == id }
        pump()
    }

    /// Forgets every id not in `ids` (the composer's attachments now): a removed or sent
    /// attachment's upload stops and its phase goes.
    public func keep(only ids: Set<String>) {
        for id in Array(phases.keys) where !ids.contains(id) { remove(id) }
    }

    /// Forgets everything.
    public func removeAll() { keep(only: []) }

    // MARK: Queue

    private var running: Int { tasks.count }

    private func stop(_ id: String) {
        tasks.removeValue(forKey: id)?.cancel()
        generation[id, default: 0] += 1
    }

    private func pump() {
        for id in order where running < maxConcurrent {
            guard phases[id] == .waiting, tasks[id] == nil, let job = jobs[id] else { continue }
            run(id, job)
        }
    }

    private func run(_ id: String, _ job: Job) {
        guard let uploader else {
            phases[id] = .failed(message: offlineMessage)
            return
        }
        generation[id, default: 0] += 1
        let started = generation[id, default: 0]
        let meter = ProgressMeter { [weak self] sent, total in
            Task { @MainActor [weak self] in
                guard let self, self.generation[id] == started, self.phases[id]?.isActive == true else { return }
                // Reports hop to the main actor on tasks of their own, which may land out of order:
                // the ring never runs backwards.
                if case .uploading(let shown, _)? = self.phases[id], sent < shown { return }
                self.phases[id] = .uploading(sent: sent, total: total)
            }
        }
        tasks[id] = Task { @MainActor [weak self] in
            let outcome: AttachmentUploadPhase
            do {
                let path = try await uploader(job.payload, job.name, meter.report)
                outcome = .done(path: path)
            } catch is CancellationError {
                outcome = .cancelled
            } catch {
                outcome = .failed(message: Self.message(error))
            }
            // A cancel or remove moved the generation: its phase is set already.
            guard let self, self.generation[id] == started else { return }
            self.tasks[id] = nil
            self.phases[id] = outcome
            self.pump()
        }
    }

    static func message(_ error: any Error) -> String {
        if let failure = error as? LinkUpload.Failure { return failure.message }
        if let link = error as? LinkError { return link.message }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

/// Thins the link's per-chunk reports to the ones the ring can show (a whole percent, or the
/// last byte), so a 4 GB video does not post 20,000 main-actor updates.
final class ProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastPercent = -1
    private var finished = false
    private let post: @Sendable (Int, Int) -> Void

    init(post: @escaping @Sendable (Int, Int) -> Void) { self.post = post }

    var report: LinkUpload.OnProgress {
        { [self] sent, total in
            let percent = total > 0 ? Int((Double(sent) / Double(total) * 100).rounded(.down)) : 100
            let shouldPost = lock.withLock { () -> Bool in
                // A new percent (up, or down when a resumed try starts behind), or the last byte.
                let last = sent >= total
                guard percent != lastPercent || (last && !finished) else { return false }
                lastPercent = percent
                finished = last
                return true
            }
            if shouldPost { post(sent, total) }
        }
    }
}
