public import CmuxNextCompat
public import CmuxNextWakeups
public import CmuxNextDaemon
import Foundation
public import Observation

/// Every harness's icon for the native surfaces (user 12922): the `iconSpec`s of this Mac's acpmux
/// `_acpmux/harnesses`, read once acpmux answers and again on each `_acpmux/harnesses_changed`.
/// The tab strip and sidebar read ``icons`` (through `HarnessIconArtwork`), so a profile's new
/// icon shows on them as the daemon announces it.
///
/// ```swift
/// let book = HarnessIconBook(work: work, build: build, mock: false)
/// book.start()
/// ```
@MainActor
@Observable
public final class HarnessIconBook {
    /// The icons of the last reply; ``HarnessIcons/none`` until acpmux answered.
    public private(set) var icons: HarnessIcons = .none

    @ObservationIgnored private let environment: @Sendable () -> AcpmuxEnvironment?
    @ObservationIgnored private let work: BackgroundWork
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let coalesce: Duration
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private let statusSession = AcpmuxStatusSessionSlot()

    /// The app's resolver runs on the blocking file lane, including executable and signature checks.
    /// `kept`: the last launch's icons (``seed(_:)``), drawn until acpmux answers.
    public convenience init(work: BackgroundWork, build: BuildIdentity?, mock: Bool, kept: HarnessIcons = .none) {
        self.init(work: work, environment: { AcpmuxEnvironment.app(build: build, mock: mock) })
        seed(kept)
    }

    /// - Parameters:
    ///   - work: The app's bounded blocking lanes; resolution never runs on the caller's actor.
    ///   - environment: This Mac's acpmux, or nil while it is not known yet.
    ///   - clock: The reconnect delay's clock (tests pass their own).
    public init(work: BackgroundWork, environment: @escaping @Sendable () -> AcpmuxEnvironment?,
                clock: any Clock<Duration> = ContinuousClock(), coalesce: Duration = .seconds(1)) {
        self.work = work
        self.environment = environment
        self.clock = clock
        self.coalesce = coalesce
    }

    /// Starts reading and following the harness list; a second call does nothing.
    public func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in await self?.follow() }
    }

    /// Stops following the list (the app quits).
    public func stop() {
        loop?.cancel()
        loop = nil
        statusSession.invalidate()
    }

    /// Takes the icons of one `_acpmux/harnesses` reply; observers hear only a change.
    /// - Parameter next: The reply's icons, decoded off the main actor (``decode(_:using:)``).
    public func apply(_ next: HarnessIcons) {
        answered = true
        if next != icons { icons = next }
    }

    /// The icons the last launch's chat tabs drew (`KeptChatFaces.harnessIcons`), laid in before acpmux's first
    /// reply so a relaunch draws each chat's harness icon in its first frame. A reply already read wins; the
    /// first reply replaces these, and observers hear it only when it differs.
    /// - Parameter kept: The kept icons.
    public func seed(_ kept: HarnessIcons) {
        guard icons == .none, kept != .none, !answered else { return }
        icons = kept
    }

    /// Whether an acpmux reply has been applied: a kept seed never covers it.
    @ObservationIgnored private var answered = false

    func resolveEnvironment() async -> AcpmuxEnvironment? {
        try? await work.run(.userVisible, mayBlock: .files, environment)
    }

    /// Decodes a reply on the CPU lane: image icons are inline base64, so parsing the reply on the
    /// main actor stalled it (hang-watch 8a1dbcadaa, cmuxterm-hq#11534).
    /// - Parameters:
    ///   - data: The reply's JSON bytes.
    ///   - decode: The decoder (tests pass one that records its thread).
    func decode(_ data: Data, using decode: @escaping @Sendable (Data) -> HarnessIcons? = { HarnessIcons(harnessesReplyData: $0) }) async -> HarnessIcons? {
        (try? await work.run(.userVisible, mayBlock: .cpu) { decode(data) }) ?? nil
    }

    private func follow() async {
        var delay: Duration = .seconds(1)
        // wakeup-allow: each pass awaits the daemon's watch (event-driven) or the bounded reconnect delay below
        while !Task.isCancelled {
            if let environment = await resolveEnvironment(), !Task.isCancelled, await refresh(environment) {
                delay = .seconds(1)
                for await _ in Self.changes(environment) {
                    _ = await refresh(environment)
                    if coalesce > .zero {
                        // wakeup-allow: one trailing coalesce sleep per harness-change burst; AsyncStream(.bufferingNewest(1)) collapses notifications meanwhile and nothing wakes at rest
                        try? await clock.sleep(for: coalesce)
                    }
                }
            }
            // wakeup-allow: a bounded reconnect delay (1 s doubling to 30 s) after acpmux was not up
            // yet or closed the watch (a restart); the loop's Task is cancelled by stop().
            do { try await clock.sleep(for: delay) } catch { return }
            delay = min(delay * 2, .seconds(30))
        }
    }

    private func refresh(_ environment: AcpmuxEnvironment) async -> Bool {
        let reused = statusSession.session(for: environment.socketPath)
        guard let data = try? await environment.harness(.list, session: reused),
              let next = await decode(data) else { return false }
        apply(next)
        return true
    }

    /// Each `_acpmux/harnesses_changed`, until the daemon closes the watch.
    private static func changes(_ environment: AcpmuxEnvironment) -> AsyncStream<Void> {
        // One pending change is enough: each refresh reads the whole list.
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let watch = environment.watchHarnesses { continuation.yield() }
            let ended = Task { await watch.value; continuation.finish() }
            continuation.onTermination = { _ in watch.cancel(); ended.cancel() }
        }
    }
}
