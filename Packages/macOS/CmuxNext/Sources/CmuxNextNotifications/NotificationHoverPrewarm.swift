public import AppKit

/// Tracks hover vs keyboard-selection prewarm state for the notifications panel and clears the
/// receiving sidebar cleanly when the active window changes or the panel closes.
@MainActor
public final class NotificationsPanelPrewarmTracker<Receiver: AnyObject> {
    private var hoveredRow: NotificationsPanelRow?
    private var prewarmByHover = false
    private weak var receiver: Receiver?
    private var lastTarget: (String?, String?) = (nil, nil)

    public init() {}
    nonisolated deinit {}

    public func setHovered(_ row: NotificationsPanelRow?) {
        hoveredRow = row
        prewarmByHover = row != nil
    }

    public func preferSelection() {
        prewarmByHover = false
    }

    public func targetRow(selected: NotificationsPanelRow?) -> NotificationsPanelRow? {
        prewarmByHover ? (hoveredRow ?? selected) : (selected ?? hoveredRow)
    }

    public func sync(
        receiver: Receiver?,
        workspace: String?,
        tab: String?,
        apply: (Receiver, String?, String?) -> Void
    ) {
        if self.receiver !== receiver {
            clearTarget(apply: apply)
        }
        guard workspace != lastTarget.0 || tab != lastTarget.1 else { return }
        guard let receiver else {
            lastTarget = (nil, nil)
            return
        }
        self.receiver = (workspace != nil || tab != nil) ? receiver : nil
        lastTarget = (workspace, tab)
        apply(receiver, workspace, tab)
    }

    public func reset(clear: (Receiver) -> Void) {
        hoveredRow = nil
        prewarmByHover = false
        clearTarget { receiver, _, _ in clear(receiver) }
    }

    private func clearTarget(apply: (Receiver, String?, String?) -> Void) {
        let previous = receiver
        receiver = nil
        guard lastTarget.0 != nil || lastTarget.1 != nil else { return }
        lastTarget = (nil, nil)
        if let previous { apply(previous, nil, nil) }
    }
}

/// Runs a closure when a notifications context menu item is chosen.
@MainActor
public final class NotificationsMenuHandler: NSObject {
    private let run: () -> Void

    public init(_ run: @escaping () -> Void) {
        self.run = run
        super.init()
    }

    @objc public func fire() { run() }
}
