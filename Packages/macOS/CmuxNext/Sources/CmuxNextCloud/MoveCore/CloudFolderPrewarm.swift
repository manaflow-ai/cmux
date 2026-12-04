public import Foundation
import os

/// Speculatively pre-warms a local folder's Cloud preflight estimate, machine-size warm spare,
/// and on-disk projection cache (`cmux link project prewarm`) while the person is on a Cloud
/// composer or typing.
///
/// Deduplicated per canonical upload root with a cooldown so repeated keystrokes and tab switches
/// never spawn competing walks. Never runs for broad paths (home directory, `/`) or folders the
/// caller did not authorize.
@MainActor
public final class CloudFolderPrewarm {
    public struct Dependencies {
        /// Runs `cmux link start-chat preflight --local <root>` and returns its answer (nil when no CLI is ready).
        public var preflight: @MainActor (_ root: String) async -> CloudMoveCLI.StartChatPreflight?
        /// Runs `cmux link project prewarm <root>` to populate the shared on-disk projection cache.
        public var projectPrewarm: @MainActor (_ root: String) async -> Bool
        /// Resolves a chat folder to its upload root (nil or `isTooBroad` skips pre-warming).
        public var uploadRoot: @MainActor (_ folder: String) -> String?
        /// Monotonic clock for cooldown checks.
        public var now: @MainActor () -> ContinuousClock.Instant

        public init(preflight: @escaping @MainActor (String) async -> CloudMoveCLI.StartChatPreflight?,
                    projectPrewarm: @escaping @MainActor (String) async -> Bool,
                    uploadRoot: @escaping @MainActor (String) -> String? = Self.defaultUploadRoot,
                    now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
            (self.preflight, self.projectPrewarm, self.uploadRoot, self.now) = (preflight, projectPrewarm, uploadRoot, now)
        }

        public static func defaultUploadRoot(_ folder: String) -> String? {
            guard let resolved = CloudMoveFolder(chat: folder), !resolved.isTooBroad else { return nil }
            return resolved.root
        }
    }

    private static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud.prewarm")

    /// Minimum gap between completed pre-warms of the same upload root.
    public let cooldown: Duration
    private let dependencies: Dependencies
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var lastCompleted: [String: ContinuousClock.Instant] = [:]
    private var generation = 0

    public init(_ dependencies: Dependencies, cooldown: Duration = .seconds(45)) {
        self.dependencies = dependencies
        self.cooldown = cooldown
    }

    public static func live(cli: @escaping @MainActor () -> URL?) -> CloudFolderPrewarm {
        CloudFolderPrewarm(.init(
            preflight: { root in
                guard let binary = cli() else { return nil }
                return await CloudMoveCLI(binary: binary).startChatPreflightAnswer(local: root)
            },
            projectPrewarm: { root in
                guard let binary = cli() else { return false }
                return await CloudMoveCLI(binary: binary).projectPrewarm(local: root)
            }
        ))
    }

    /// Starts a fire-and-forget pre-warm for `folder` if its upload root is eligible, not already
    /// in flight, and past its cooldown. `onSize` is called when preflight reports a machine size
    /// larger than `sm` (e.g. `md` or `lg` for large projected workspaces) so the warm spare pool
    /// can warm the right shape before Send.
    public func warm(folder: String, onSize: @escaping @MainActor (CloudChatSize) -> Void = { _ in }) {
        guard let root = dependencies.uploadRoot(folder), !root.isEmpty else { return }
        if inFlight[root] != nil { return }
        let now = dependencies.now()
        if let previous = lastCompleted[root], previous.duration(to: now) < cooldown { return }
        let gen = generation
        // task-owner: inFlight[root]; bounded by preflight (2m) and projectPrewarm (10m), cancelled on reset()
        inFlight[root] = Task { [weak self] in
            guard let self else { return }
            let began = self.dependencies.now()
            Self.log.info("folder prewarm begin root=\(CloudMoveCLI.shownFolder(root), privacy: .public)")
            if let answer = await self.dependencies.preflight(root),
               self.generation == gen,
               case .passed(_, let needed, let footprint) = answer {
                let desired = [needed, footprint].compactMap { $0 }.max()
                if let desired, desired > .sm {
                    Self.log.info("folder prewarm sized root=\(CloudMoveCLI.shownFolder(root), privacy: .public) size=\(desired.rawValue, privacy: .public)")
                    onSize(desired)
                }
            }
            guard self.generation == gen, !Task.isCancelled else {
                self.finish(root: root, gen: gen, completed: false)
                return
            }
            let ok = await self.dependencies.projectPrewarm(root)
            let ms = Int(began.duration(to: self.dependencies.now()) / .milliseconds(1))
            Self.log.info("folder prewarm end root=\(CloudMoveCLI.shownFolder(root), privacy: .public) ok=\(ok) ms=\(ms, privacy: .public)")
            self.finish(root: root, gen: gen, completed: ok)
        }
    }

    /// Waits for an in-flight pre-warm of `root` to finish (tests).
    public func settled(_ root: String) async {
        await inFlight[root]?.value
    }

    /// Cancels in-flight pre-warms and clears cooldowns (called on sign-out, policy disable, or account switch).
    public func reset() {
        generation += 1
        for task in inFlight.values { task.cancel() }
        inFlight = [:]
        lastCompleted = [:]
    }

    private func finish(root: String, gen: Int, completed: Bool) {
        guard generation == gen else { return }
        inFlight[root] = nil
        if completed {
            lastCompleted[root] = dependencies.now()
        }
    }
}
