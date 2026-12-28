import AppKit
import CmuxNextDesign
import CmuxNextWakeups

/// Classic's full-width New Cloud Machine, between the header and the list: what ⇧⌘Y does. Its keys show while Command is
/// held, as everywhere in cmux.
final class ClassicCloudNewMachineButton: NSView {
    static let height: CGFloat = 26

    var onPress: (() -> Void)? {
        get { button.onPress }
        set { button.onPress = newValue }
    }
    /// The action's keys as the person set them; nil: none.
    var shortcut: (() -> String?)?
    /// Whether holding Command shows keys (`shortcuts.showModifierHoldHints`).
    var showsHints: (() -> Bool)?
    var isEnabled: Bool {
        get { button.isEnabled }
        set { button.isEnabled = newValue }
    }

    private let button = ClassicCloudPressButton(label: ClassicCloudStrings.newCloudMachine)
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: ClassicCloudStrings.newCloudMachine)
    private(set) lazy var hint = NSTextField(labelWithString: "")
    private let hold = DemandTimer(owner: "classic-cloud.shortcut-hint")
    private var monitor: Any?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        button.setAccessibilityIdentifier("cmux.classicCloud.new")
        button.restFill = { Palette.hoverFill }
        icon.image = .icon(symbol: "plus", size: 12)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hint.isHidden = true
        let row = NSStackView(views: [icon, label])
        row.spacing = Metrics.space2
        for view in [row, hint] {
            view.translatesAutoresizingMaskIntoConstraints = false
            button.addSubview(view)
        }
        addSubview(button)
        // The pane folds the whole of it away by its height, so the lower edge gives.
        let bottom = button.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space1)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space3),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space3),
            button.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space2),
            bottom,
            button.heightAnchor.constraint(equalToConstant: Self.height),
            row.centerXAnchor.constraint(equalTo: button.centerXAnchor), row.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: button.leadingAnchor, constant: Metrics.space2),
            hint.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -Metrics.space3),
            hint.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        showHint(false)
        guard window != nil else { return }
        button.themedToolTip = ClassicCloudStrings.newCloudMachine
        button.themedToolTipShortcut = shortcut?()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.commandChanged(event.modifierFlags)
            return event
        }
    }

    /// Command alone, held a moment, shows the keys; anything else hides them.
    func commandChanged(_ flags: NSEvent.ModifierFlags) {
        guard flags.intersection([.command, .control, .option, .shift]) == .command, window?.isKeyWindow == true, showsHints?() != false else {
            return showHint(false)
        }
        hold.schedule(after: .milliseconds(300)) { @MainActor [weak self] in self?.showHint(true) }
    }

    func showHint(_ shows: Bool) {
        if !shows { hold.cancel() }
        let keys = shows ? shortcut?() ?? "" : ""
        hint.stringValue = keys
        hint.isHidden = keys.isEmpty
    }

    func applyColors() {
        performWithTheme {
            (label.font, label.textColor) = (Typography.bodyEmphasized, Palette.textPrimary)
            (hint.font, hint.textColor) = (Typography.caption, Palette.textSecondary)
            icon.contentTintColor = Palette.textPrimary
        }
        button.paint()
    }
}
