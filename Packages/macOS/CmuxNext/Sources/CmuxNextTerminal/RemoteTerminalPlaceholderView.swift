package import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Provided by the workbench so these labels use the same catalog as its machine controls.
@MainActor
package protocol RemoteTerminalLabels {
    static func placeholderOffline(_ machine: String) -> String
    static func placeholderUnknown(_ machine: String) -> String
    static var placeholderConnect: String { get }
    static var placeholderNoSnapshot: String { get }
}

/// What a remote-terminal tab shows while its terminal's session is not
/// attached (plans/cmux-next/data-model.md 1.4): the machine, its state,
/// Connect when the user can start it, and the last screen the home
/// session saved. Never drops the reference.
package final class RemoteTerminalPlaceholderView: NSView, PaneCommitMotionPicture {
    package enum State: Equatable {
        /// The session is connecting (or its terminal is being attached).
        case reconnecting
        /// The session is known but not connected; Connect retries it.
        case offline
        /// This Mac never connected the session.
        case unknown
    }

    private let icon = NSImageView()
    private let status = ChromeLabel(labelWithString: "")
    private let connect = ThemedBezelButton()
    private let snapshotView = NSTextView()
    private let scroll = OverlayScrollView()
    package private(set) var state: State = .reconnecting
    package private(set) var machine = ""
    package var onConnect: (() -> Void)?

    /// The glyph drawn (tests).
    package var glyph: NSImage? { icon.image }

    private let labels: any RemoteTerminalLabels.Type

    package init(labels: any RemoteTerminalLabels.Type) {
        self.labels = labels
        super.init(frame: .zero)
        wantsLayer = true
        icon.image = NSImage.icon(.machineRemote, size: .iconRowSize(forLabelPointSize: NSFont.systemFontSize))
        status.font = .systemFont(ofSize: TypeScale.body, weight: TypeScale.emphasis)
        status.lineBreakMode = .byTruncatingMiddle
        connect.title = labels.placeholderConnect
        (connect.bezelStyle, connect.controlSize, connect.target, connect.action) = (.rounded, .small, self, #selector(connectPressed))
        (snapshotView.isEditable, snapshotView.isSelectable, snapshotView.drawsBackground) = (false, true, false)
        snapshotView.font = .monospacedSystemFont(ofSize: TypeScale.detail, weight: TypeScale.regular)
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

    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    package override func viewDidMoveToWindow() {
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
    package required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    package func show(machine: String, state: State, snapshot: String?) {
        self.machine = machine
        self.state = state
        // A reattach shows the saved screen alone, however long it takes (Leo, 2026-11-24: "let's just keep optimistically connecting").
        status.stringValue = switch state {
        case .reconnecting: ""
        case .offline: labels.placeholderOffline(machine)
        case .unknown: labels.placeholderUnknown(machine)
        }
        connect.isHidden = state != .offline || onConnect == nil
        setSnapshot(snapshot)
        status.isHidden = state == .reconnecting
        setAccessibilityLabel(state == .reconnecting ? machine : status.stringValue)
    }

    package func setSnapshot(_ snapshot: String?) {
        let text = snapshot.flatMap { $0.isEmpty ? nil : $0 } ?? labels.placeholderNoSnapshot
        guard snapshotView.string != text else { return }
        snapshotView.string = text
        snapshotView.scrollToEndOfDocument(nil)
    }

    package var snapshotText: String { snapshotView.string }
    package var statusText: String { status.stringValue }

    @objc private func connectPressed() { onConnect?() }
}
