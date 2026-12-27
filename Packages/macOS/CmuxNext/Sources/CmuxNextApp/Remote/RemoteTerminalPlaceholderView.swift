import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// What a remote-terminal tab shows while its terminal's session is not
/// attached (plans/cmux-next/data-model.md 1.4): the machine, its state, Connect when the user can
/// start it, and the last screen the home session saved. Never drops the reference.
final class RemoteTerminalPlaceholderView: NSView, PaneCommitMotionPicture {
    /// The session is connecting (or its terminal is being attached); known but not connected (Connect retries it); never
    /// connected on this Mac; or another of the person's Macs, whose tree does not name the terminal (Connect asks it once).
    enum State: Equatable { case reconnecting, offline, unknown, waits }

    private let icon = NSImageView()
    private let status = ChromeLabel(labelWithString: "")
    private let connect = ThemedBezelButton()
    private let snapshotView = NSTextView()
    private let scroll = OverlayScrollView()
    private(set) var state: State = .reconnecting
    private(set) var machine = ""
    var onConnect: (() -> Void)?

    var glyph: NSImage? { icon.image } // tests

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        icon.image = NSImage.icon(.machineRemote, size: .iconRowSize(forLabelPointSize: NSFont.systemFontSize))
        status.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        status.lineBreakMode = .byTruncatingMiddle
        connect.title = RemoteStrings.placeholderConnect
        (connect.bezelStyle, connect.controlSize, connect.target, connect.action) = (.rounded, .small, self, #selector(connectPressed))
        (snapshotView.isEditable, snapshotView.isSelectable, snapshotView.drawsBackground) = (false, true, false)
        snapshotView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        snapshotView.textContainerInset = NSSize(width: 12, height: 8)
        scroll.documentView = snapshotView
        (scroll.drawsBackground, scroll.hasVerticalScroller) = (false, true)
        SystemScrollers.follow(scroll)
        snapshotView.autoresizingMask = [.width]
        let header = NSStackView(views: [icon, status, connect])
        (header.orientation, header.spacing, header.alignment) = (.horizontal, 8, .centerY)
        for view in [header, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// Colors resolve in this view's theme scope (its workspace's theme).
    private func applyColors() {
        performWithTheme {
            icon.contentTintColor = Palette.textTertiary
            status.textColor = Palette.textSecondary
            snapshotView.textColor = Palette.textTertiary
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func show(machine: String, state: State, snapshot: String?) {
        self.machine = machine
        self.state = state
        // A reattach shows the saved screen alone, however long it takes (Leo, 2026-11-24: "let's just keep optimistically connecting").
        status.stringValue = switch state {
        case .reconnecting: ""
        case .offline: RemoteStrings.placeholderOffline(machine)
        case .unknown: RemoteStrings.placeholderUnknown(machine)
        case .waits: RemoteStrings.placeholderWaits(machine)
        }
        connect.isHidden = (state != .offline && state != .waits) || onConnect == nil
        setSnapshot(snapshot)
        status.isHidden = state == .reconnecting
        setAccessibilityLabel(state == .reconnecting ? machine : status.stringValue)
    }

    func setSnapshot(_ snapshot: String?) {
        let text = snapshot.flatMap { $0.isEmpty ? nil : $0 } ?? RemoteStrings.placeholderNoSnapshot
        guard snapshotView.string != text else { return }
        snapshotView.string = text
        snapshotView.scrollToEndOfDocument(nil)
    }

    var snapshotText: String { snapshotView.string }
    var statusText: String { status.stringValue }

    @objc private func connectPressed() { onConnect?() }
}
