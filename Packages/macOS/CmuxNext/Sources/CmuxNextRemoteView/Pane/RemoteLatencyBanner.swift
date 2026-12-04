import AppKit
import CmuxNextDesign

/// "View only: high latency" under the toolbar, with "Control Anyway": the app's shared toast
/// (``CmuxToastSlot``) in the toast style the person picked, as every toast and prompt. The picture stays
/// visible: view mode works on a slow path. Its close button hides it until the latency drops and rises again.
final class RemoteLatencyBanner: NSView {
    var onControlAnyway: (() -> Void)?
    /// The person closed it: it stays hidden while this episode of high latency lasts.
    private(set) var isClosed = false

    let slot = CmuxToastSlot()

    override init(frame: NSRect) {
        super.init(frame: frame)
        slot.translatesAutoresizingMaskIntoConstraints = true
        slot.autoresizingMask = [.width, .height]
        addSubview(slot)
        slot.onAction = { [weak self] in self?.onControlAnyway?() }
        // The pane places the banner by its size: a new toast (or a new style's) changes it.
        slot.onBuild = { [weak self] _ in self?.superview?.needsLayout = true }
        slot.onClose = { [weak self] in
            self?.isClosed = true
            self?.isHidden = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var fittingContentSize: NSSize { slot.fittingSize }

    override func layout() {
        super.layout()
        slot.frame = bounds
    }

    /// Shows the banner for `state`, or hides it (`shows` false; a later episode shows it again).
    func render(shows: Bool, state: RemotePaneState) {
        guard shows else {
            isClosed = false
            isHidden = true
            return
        }
        isHidden = isClosed
        let rtt = state.status?.rttMs ?? 0
        let path = state.status.map { RemoteViewStrings.path($0.path) } ?? ""
        let detail = RemoteViewStrings.latencyDetail(rtt: rtt, path: path, limit: state.interactiveMaxRttMs)
        // The time changes with every status: its words change in place, so a press on Control Anyway is
        // never lost to a new toast view.
        if let view = slot.toastView {
            view.messageLabel?.toolTip = detail
            view.detailLine?.stringValue = detail
            view.setAccessibilityHelp(detail)
            return
        }
        slot.toast = CmuxToast(
            id: "remote.latency", message: RemoteViewStrings.latencyTitle, detail: detail,
            action: CmuxToast.Action(title: RemoteViewStrings.controlAnyway),
            duration: CmuxToast.untilClosed, tone: .warning)
    }
}
