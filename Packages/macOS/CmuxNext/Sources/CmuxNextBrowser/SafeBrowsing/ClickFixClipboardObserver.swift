public import AppKit
import CmuxNextWakeups
public import Foundation

/// Observes pasteboard writes triggered while a public web tab is active and
/// warns the person when a ClickFix shell-command lure appears on the
/// clipboard (CMUX-2524).
@MainActor
public final class ClickFixClipboardObserver {
    private let pasteboard: NSPasteboard
    private let inspect: (String, URL?) -> ClickFixGuard.Finding?
    private let firstTimer: DemandTimer
    private let followUpTimer: DemandTimer
    private var lastChangeCount: Int
    /// Last clipboard changeCount that already produced a warning, so we never prompt twice for one copy.
    private var warnedChangeCount: Int?

    public init(pasteboard: NSPasteboard = .general,
                clock: any Clock<Duration> = ContinuousClock(),
                inspect: @escaping (String, URL?) -> ClickFixGuard.Finding? = ClickFixGuard.inspect) {
        self.pasteboard = pasteboard
        self.firstTimer = DemandTimer(owner: "Browser.clickFixClipboard", clock: clock)
        self.followUpTimer = DemandTimer(owner: "Browser.clickFixClipboard.followUp", clock: clock)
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

    /// Snapshots the pasteboard changeCount at gesture time (so a command the
    /// person copied earlier in Terminal is never blamed on the webpage they
    /// click next) and schedules two bounded post-gesture checks (default 150ms
    /// + 750ms) to catch both synchronous and delayed `navigator.clipboard.writeText`
    /// writes within transient user activation without polling.
    public func scheduleCheck(after delay: Duration = .milliseconds(150),
                              followUp: Duration? = .milliseconds(750),
                              sourceURL: URL?,
                              enabled: @escaping @MainActor () -> Bool,
                              onFinding: @escaping @MainActor (ClickFixGuard.Finding) -> Void) {
        // Baseline at gesture start so pre-existing clipboard contents are ignored.
        lastChangeCount = pasteboard.changeCount
        let run: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, let finding = self.checkChange(sourceURL: sourceURL, enabled: enabled()) else { return }
            onFinding(finding)
        }
        firstTimer.schedule(after: delay) { @MainActor in run() }
        if let followUp {
            followUpTimer.schedule(after: followUp) { @MainActor in run() }
        } else {
            followUpTimer.cancel()
        }
    }

    /// Clears the pasteboard after the person clicks "Clear Clipboard", ONLY
    /// when the pasteboard still holds the warned copy (so a newer copy made in
    /// another app is never wiped).
    public func clearClipboard() {
        guard let warned = warnedChangeCount, pasteboard.changeCount == warned else { return }
        pasteboard.clearContents()
        lastChangeCount = pasteboard.changeCount
        warnedChangeCount = nil
    }
}
