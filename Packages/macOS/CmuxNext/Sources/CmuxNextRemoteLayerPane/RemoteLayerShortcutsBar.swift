import AppKit
import CmuxNextDesign

/// The bar above an any-content pane whose helper the person lets take cmux's shortcuts: it says who has them, how to
/// get them back, and takes the person's Resume and Stop Allowing. It shows for as long as the helper may take them,
/// so that state is never hidden, in the look of the pane's Preview strip. cmux's own view, laid out beside the
/// helper's picture (the tab's top bar), never over it. No height while cmux has its shortcuts as in every pane.
final class RemoteLayerShortcutsBar: NSView {
    var onResume: (() -> Void)?
    var onStop: (() -> Void)?

    let label = NSTextField(wrappingLabelWithString: "")
    let resume = NSButton(title: "", target: nil, action: nil)
    let stop = NSButton(title: "", target: nil, action: nil)
    private let row = NSStackView()
    private lazy var collapsed = heightAnchor.constraint(equalToConstant: 0)
    private(set) var state = RemoteLayerShortcutsState.cmux

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        label.font = Typography.system(size: TypeScale.caption, weight: TypeScale.emphasis)
        // A narrow pane wraps the notice (it says how to get the shortcuts back), never cuts it; buttons keep their titles.
        label.maximumNumberOfLines = 4
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        resume.title = RemoteLayerStrings.shortcutsResume
        stop.title = RemoteLayerStrings.shortcutsStop
        for (button, action, id) in [(resume, #selector(resumePressed), "resume"), (stop, #selector(stopPressed), "stop")] {
            button.bezelStyle = .push
            button.controlSize = .small
            button.target = self
            button.action = action
            button.setAccessibilityIdentifier("cmux.remote-layer.shortcuts." + id)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        row.orientation = .horizontal
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 6)
        for view in [label, resume, stop] as [NSView] { row.addArrangedSubview(view) }
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        // Below required: the row gives way while the bar has no height.
        let bottom = row.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), bottom, collapsed,
        ])
        isHidden = true
        setAccessibilityIdentifier("cmux.remote-layer.shortcuts")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows who has cmux's shortcuts in the pane of the helper `name`; nothing while cmux has them as in every pane.
    func show(_ state: RemoteLayerShortcutsState, name: String) {
        self.state = state
        isHidden = state == .cmux
        collapsed.isActive = isHidden
        resume.isHidden = state != .returned
        label.stringValue = state == .returned ? RemoteLayerStrings.shortcutsReturned
            : RemoteLayerStrings.shortcutsWithHelper(name, key: RemoteLayerShortcutsReturnKey.symbols)
        // The helper has them: the Preview strip's yellow, black text in either theme, its buttons as on a light ground.
        // cmux has them back: a quiet ground of the window's own look (``updateLayer()``).
        label.textColor = state == .helper ? .black : .labelColor
        appearance = state == .helper ? NSAppearance(named: .aqua) : nil
        needsLayout = true
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    /// Run by AppKit in the bar's own appearance, so the quiet ground follows a theme change.
    override func updateLayer() {
        let ground = state == .helper ? NSColor.systemYellow.withAlphaComponent(0.92) : NSColor.unemphasizedSelectedContentBackgroundColor
        layer?.backgroundColor = ground.cgColor
    }

    /// The notice wraps at the room the bar leaves it beside its buttons.
    override func layout() {
        let insets = row.edgeInsets
        let buttons = [resume, stop].filter { !$0.isHidden }.reduce(CGFloat(0)) { $0 + $1.intrinsicContentSize.width + row.spacing }
        let room = max(0, bounds.width - insets.left - insets.right - buttons)
        if label.preferredMaxLayoutWidth != room {
            label.preferredMaxLayoutWidth = room
            label.invalidateIntrinsicContentSize()
        }
        super.layout()
    }

    @objc private func resumePressed() { onResume?() }
    @objc private func stopPressed() { onStop?() }
}
