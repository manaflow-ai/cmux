import AppKit
import CmuxNextDesign

/// The "Page unresponsive" choice over the page: the app's shared toast (``CmuxToastSlot``) in the toast
/// style the person picked, as every toast and prompt. Wait restarts the engine's hang timer (its close
/// button too: closing the question keeps waiting), Exit page ends the renderer (the tab then shows
/// `PageGoneView`). Shown only while the engine reports the hang.
final class PageUnresponsiveView: NSView {
    var onWait: (() -> Void)?
    var onExit: (() -> Void)?
    let slot = CmuxToastSlot()

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier(BrowserChromeView.pageUnresponsiveIdentifier)
        slot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(slot)
        NSLayoutConstraint.activate([
            slot.leadingAnchor.constraint(equalTo: leadingAnchor),
            slot.trailingAnchor.constraint(equalTo: trailingAnchor),
            slot.topAnchor.constraint(equalTo: topAnchor),
            slot.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        slot.onAction = { [weak self] in self?.onWait?() }
        slot.onClose = { [weak self] in self?.onWait?() }
        slot.onSecondaryAction = { [weak self] in self?.onExit?() }
        slot.onBuild = { view in
            view.actionButton?.setAccessibilityIdentifier(BrowserChromeView.pageUnresponsiveWaitIdentifier)
            view.secondaryButton?.setAccessibilityIdentifier(BrowserChromeView.pageUnresponsiveExitIdentifier)
        }
        slot.toast = CmuxToast(
            id: "browser.unresponsive", message: Strings.pageUnresponsiveTitle, detail: Strings.pageUnresponsiveMessage,
            action: CmuxToast.Action(title: Strings.pageUnresponsiveWait),
            secondaryAction: CmuxToast.Action(title: Strings.pageUnresponsiveExit),
            duration: CmuxToast.untilClosed, tone: .warning)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
