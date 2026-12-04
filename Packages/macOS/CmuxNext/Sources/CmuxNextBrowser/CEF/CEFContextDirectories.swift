import CmuxNextCompat
import Foundation

/// The cache directory of a profile's request context, made before its first page: CEF refuses a request context whose
/// directory is missing. A new pane host asks for it off the main thread (``prepare(_:)``, `CEFRuntime.host(for:)`); the
/// page's browser, made at least a frame later (`CEFPaneHost.ensureCreated`), finds it made and touches no disk there
/// (``take(_:)``). A browser made before the directory is there makes it itself, on the main thread, as before.
///
/// A directory counts as made only once, for the one creation that follows its preparation: a profile's directory is
/// never moved aside while the process uses the profile (`CEFRuntime.usedProfiles`, which `host(for:)` fills first), and
/// a later window of the profile makes (or finds) it again.
final class CEFContextDirectories {
    /// Directories made off the main thread and not yet taken by a creation.
    private var made: Set<String> = []
    /// Directories being made off the main thread now.
    private var making: Set<String> = []

    init() {}

    /// Makes `path` off the main thread, for the next ``take(_:)`` of it.
    func prepare(_ path: String) {
        guard !made.contains(path), making.insert(path).inserted else { return }
        // task-owner: one directory, made off the main thread; the main actor records it once it is there.
        Task { [weak self] in
            let done = await CEFContextDirectories.make(path)
            guard let self else { return }
            making.remove(path)
            if done { made.insert(path) }
        }
    }

    /// Whether ``prepare(_:)`` made `path`, taken once: false means the caller makes it, as before.
    func take(_ path: String) -> Bool {
        made.remove(path) != nil
    }

    @concurrent
    private nonisolated static func make(_ path: String) async -> Bool {
        (try? FileManager.checked.createDirectory(at: URL(filePath: path), withIntermediateDirectories: true)) != nil
    }
}
