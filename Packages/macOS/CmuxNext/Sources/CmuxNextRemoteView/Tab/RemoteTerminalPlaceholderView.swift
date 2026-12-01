public import AppKit
public import CmuxNextDesign
import CmuxNextIcons

/// What a remote-terminal tab shows while its terminal's session is not
/// attached (plans/cmux-next/data-model.md 1.4): the machine, its state,
/// Connect when the user can start it, and the last screen the home
/// session saved. Never drops the reference.
public final class RemoteTerminalPlaceholderView: NSView, PaneCommitMotionPicture {
    public enum State: Equatable, Sendable {
        /// The session is connecting (or its terminal is being attached).
        case reconnecting
        /// The session is known but not connected; Connect retries it.
        case offline
        /// This Mac never connected the session.
        case unknown
        /// The session's Cloud machine is paused; Connect wakes it.
        case paused
    }

    private let icon = NSImageView()
    private let status = ChromeLabel(labelWithString: "")
    private let connect = ThemedBezelButton()
    private let snapshotView = NSTextView()
    private let scroll = OverlayScrollView()
    public private(set) var state: State = .reconnecting
    public private(set) var machine = ""
    public var onConnect: (() -> Void)?

    /// The glyph drawn (tests).
    public var glyph: NSImage? { icon.image }

    override public init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        icon.image = NSImage.icon(.machineRemote, size: .iconRowSize(forLabelPointSize: NSFont.systemFontSize))
        status.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        status.lineBreakMode = .byTruncatingMiddle
        connect.title = Self.connectTitle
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

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override public func viewDidMoveToWindow() {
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

    public func show(machine: String, state: State, snapshot: String?) {
        self.machine = machine
        self.state = state
        // A reattach shows the saved screen alone, however long it takes (Leo, 2026-11-24: "let's just keep optimistically connecting").
        status.stringValue = Self.statusText(state, machine: machine)
        connect.isHidden = (state != .offline && state != .paused) || onConnect == nil
        setSnapshot(snapshot)
        status.isHidden = state == .reconnecting
        setAccessibilityLabel(state == .reconnecting ? machine : status.stringValue)
    }

    public func setSnapshot(_ snapshot: String?) {
        let text = snapshot.flatMap { $0.isEmpty ? nil : $0 } ?? Self.noSnapshot
        guard snapshotView.string != text else { return }
        snapshotView.string = text
        snapshotView.scrollToEndOfDocument(nil)
    }

    public var snapshotText: String { snapshotView.string }
    public var statusText: String { status.stringValue }

    @objc private func connectPressed() { onConnect?() }
}

/// The placeholder's words (Resources/Localizable.xcstrings): a paused Cloud machine says so plainly.
public extension RemoteTerminalPlaceholderView {
    nonisolated static func statusText(_ state: State, machine: String) -> String {
        switch state {
        case .reconnecting: ""
        case .offline: String(format: String(localized: "remote.terminal.offline", defaultValue: "%@ is offline", bundle: .localizedModule), machine)
        case .unknown: String(format: String(localized: "remote.terminal.unknown", defaultValue: "%@ is not connected on this Mac", bundle: .localizedModule), machine)
        case .paused: String(format: String(localized: "remote.terminal.paused", defaultValue: "%@ is paused. Connect wakes it.", bundle: .localizedModule), machine)
        }
    }

    nonisolated static var noSnapshot: String { String(localized: "remote.terminal.noSnapshot", defaultValue: "No saved screen", bundle: .localizedModule) }
    nonisolated static var connectTitle: String { String(localized: "remote.terminal.connect", defaultValue: "Connect", bundle: .localizedModule) }
}
