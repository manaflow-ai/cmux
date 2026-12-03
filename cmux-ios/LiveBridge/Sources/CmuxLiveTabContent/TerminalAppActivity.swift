import UIKit

/// Tells the terminals when the app leaves the foreground and comes back.
///
/// Going to the background (or the lock screen) releases every terminal's size on its Mac and
/// saves the pages for the next cold launch; a short background task keeps the app running long
/// enough for the releases to reach the Macs (the Mac's own size lease covers one that never lands).
@MainActor
final class TerminalAppActivity {
    private var observers: [any NSObjectProtocol] = []
    /// The app is in the foreground: only then does a shown terminal size its Mac's terminal.
    private(set) var isActive = UIApplication.shared.applicationState != .background

    init(changed: @escaping @MainActor (_ active: Bool) -> Void) {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    let release = SizeReleaseTask()
                    release.begin()
                    self?.isActive = false
                    changed(false)
                    release.end(after: .seconds(2))
                }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isActive = true
                    changed(true)
                }
            },
        ]
    }
}

/// The background task around the size releases: begun before the sessions release their sizes,
/// ended after a bound or when iOS runs out of time, whichever is first.
@MainActor
private final class SizeReleaseTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    func begin() {
        id = UIApplication.shared.beginBackgroundTask(withName: "terminal-size-release") { [weak self] in
            Task { @MainActor in self?.finish() }
        }
    }

    /// An intentional bounded delay: the releases' time to reach the Mac.
    func end(after bound: Duration) {
        guard id != .invalid else { return }
        Task { @MainActor in
            try? await Task.sleep(for: bound)
            self.finish()
        }
    }

    private func finish() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
