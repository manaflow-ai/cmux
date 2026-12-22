import AppKit
import CmuxRemoteLayerKit

/// The sample's notification and badge row (PROTOCOL.md, "Notifications and badges"): Notify posts a notification
/// through cmux on this pane's tab, Badge +1 counts up the badge on this pane's tab and its Settings row, Clear Badge takes it off.
/// Neither needs access to cmux: both go on the pane's own surface (`surface.message` under protocol 2).
@MainActor
final class SampleAttentionRow: NSView {
    var log: ((String) -> Void)?
    private let status = NSTextField(labelWithString: "badge: none")
    private let notifyButton = NSButton(title: "Notify", target: nil, action: nil)
    private let badgeButton = NSButton(title: "Badge +1", target: nil, action: nil)
    private let clearButton = NSButton(title: "Clear Badge", target: nil, action: nil)
    private weak var helper: RemoteLayerSurface?
    private var notes = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setAccessibilityLabel("Badge")
        for (button, action) in [(notifyButton, #selector(notify)), (badgeButton, #selector(countUp)), (clearButton, #selector(clear))] {
            button.bezelStyle = .push
            button.target = self
            button.action = action
            addSubview(button)
        }
        addSubview(status)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let buttonWidth = min(110, bounds.width * 0.24)
        clearButton.frame = NSRect(x: bounds.width - buttonWidth, y: 0, width: buttonWidth, height: bounds.height)
        badgeButton.frame = NSRect(x: bounds.width - buttonWidth * 2 - 8, y: 0, width: buttonWidth, height: bounds.height)
        notifyButton.frame = NSRect(x: bounds.width - buttonWidth * 3 - 16, y: 0, width: buttonWidth, height: bounds.height)
        status.frame = NSRect(x: 0, y: (bounds.height - 18) / 2, width: max(bounds.width - buttonWidth * 3 - 24, 0), height: 18)
    }

    /// Uses `surface`'s notifications and badge: this pane's own.
    func follow(_ helper: RemoteLayerSurface) {
        self.helper = helper
        show()
    }

    private func show() {
        let badge = helper?.badge ?? 0
        status.stringValue = badge > 0 ? "badge: \(badge)" : "badge: none"
        status.setAccessibilityValue(String(badge))
    }

    @objc private func notify() {
        guard let helper else { return }
        notes += 1
        let sent = helper.notify(title: "Sample Helper", body: "Notification \(notes) from the sample helper")
        log?(sent ? "notify: sent notification \(notes)" : "notify: no pane connected")
    }

    @objc private func countUp() {
        guard let helper else { return }
        helper.setBadge(helper.badge + 1)
        log?("badge: \(helper.badge)")
        show()
    }

    @objc private func clear() {
        helper?.clearBadge()
        log?("badge: cleared")
        show()
    }
}
