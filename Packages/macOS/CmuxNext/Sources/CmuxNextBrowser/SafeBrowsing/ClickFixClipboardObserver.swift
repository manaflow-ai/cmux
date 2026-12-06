import AppKit
import CmuxNextWakeups
import Foundation

/// Observes pasteboard writes triggered while a public web tab is active and
/// warns the person when a ClickFix shell-command lure appears on the
/// clipboard (CMUX-2524).
@MainActor
public final class ClickFixClipboardObserver {
    private let pasteboard: NSPasteboard
    private let inspect: (String, URL?) -> ClickFixGuard.Finding?
    private let timer: DemandTimer
    private var lastChangeCount: Int
    /// Last clipboard changeCount that already produced a warning, so we never prompt twice for one copy.
    private var warnedChangeCount: Int?

    public init(pasteboard: NSPasteboard = .general,
                clock: any Clock<Duration> = ContinuousClock(),
                inspect: @escaping (String, URL?) -> ClickFixGuard.Finding? = ClickFixGuard.inspect) {
        self.pasteboard = pasteboard
        self.timer = DemandTimer(owner: "Browser.clickFixClipboard", clock: clock)
        self.inspect = inspect
        self.lastChangeCount = pasteboard.changeCount
    }

    /// Checks whether the clipboard changed since the last observation while
    /// `sourceURL` was active. Returns the ClickFix finding when a suspicious
    /// command was copied from a public web page; nil otherwise.
    public func checkChange(sourceURL: URL?, enabled: Bool) -> ClickFixGuard.Finding? {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return nil }
        lastChangeCount = count
        guard enabled, warnedChangeCount != count,
              let text = pasteboard.string(forType: .string),
              let finding = inspect(text, sourceURL) else { return nil }
        warnedChangeCount = count
        return finding
    }

    /// Schedules one bounded post-gesture check so renderer-side
    /// `navigator.clipboard.writeText` IPC has time to update the pasteboard
    /// without polling. Subsequent clicks coalesce into the latest check.
    public func scheduleCheck(after delay: Duration = .milliseconds(150),
                              sourceURL: URL?,
                              enabled: @escaping @MainActor () -> Bool,
                              onFinding: @escaping @MainActor (ClickFixGuard.Finding) -> Void) {
        timer.schedule(after: delay) { @MainActor [weak self] in
            guard let self, let finding = self.checkChange(sourceURL: sourceURL, enabled: enabled()) else { return }
            onFinding(finding)
        }
    }

    /// Clears the pasteboard after the person clicks "Clear Clipboard".
    public func clearClipboard() {
        pasteboard.clearContents()
        lastChangeCount = pasteboard.changeCount
    }
}
