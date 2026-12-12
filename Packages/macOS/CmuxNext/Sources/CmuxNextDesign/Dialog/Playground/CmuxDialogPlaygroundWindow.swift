import AppKit

/// A fixed confirmation sheet that exercises the same dialog card and button views used by app overlays.
@MainActor
public final class CmuxDialogPlaygroundWindow {
    private var window: NSWindow?

    public init() {}

    public func show() {
        let window = window ?? makeWindow()
        self.window = window
        window.contentView = CmuxDialogPlaygroundView()
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 420),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Dialog Playground"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 520, height: 340)
        window.setAccessibilityIdentifier("cmux.dialogPlayground")
        window.center()
        return window
    }
}

@MainActor
private final class CmuxDialogPlaygroundView: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .aqua)
        setAccessibilityIdentifier("cmux.dialogPlayground.content")
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        Palette.windowBackground.setFill()
        dirtyRect.fill()
    }

    private func build() {
        let title = ThemedLabel(labelWithString: "Leave this workspace?")
        title.font = Typography.bodyEmphasized
        title.themeColor = { Palette.textPrimary }
        let message = ThemedLabel(wrappingLabelWithString: "Two agents are still working here. You can leave them running in the background.")
        message.font = Typography.body
        message.themeColor = { Palette.textSecondary }
        message.maximumNumberOfLines = 2

        let cancel = CmuxDialogButtonView(.cancel(), hint: .escape, keycap: true, target: self, action: #selector(cancelPressed))
        let leave = CmuxDialogButtonView(CmuxDialogButton(id: "leave", title: "Leave", role: .default), hint: .return,
                                         keycap: true, target: self, action: #selector(leavePressed))
        cancel.setAccessibilityIdentifier("cmux.dialogPlayground.cancel")
        leave.setAccessibilityIdentifier("cmux.dialogPlayground.leave")
        let buttons = NSStackView(views: [cancel, leave])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = Metrics.space2

        let content = NSStackView(views: [title, message, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = Metrics.space3
        content.edgeInsets = NSEdgeInsets(top: CmuxDialogMetrics.cardPadding, left: CmuxDialogMetrics.cardPadding,
                                          bottom: CmuxDialogMetrics.cardPadding, right: CmuxDialogMetrics.cardPadding)
        content.translatesAutoresizingMaskIntoConstraints = false
        message.widthAnchor.constraint(equalToConstant: 430).isActive = true
        let card = CmuxDialogCardSurface(content: content, activeLook: nil)
        card.glass.samplesBehindWindow = false
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 500),
            card.heightAnchor.constraint(equalToConstant: 210),
        ])
    }

    @objc private func cancelPressed() {}
    @objc private func leavePressed() {}
}
