import AppKit
import CmuxNextDesign
import UniformTypeIdentifiers

/// What an any-content pane shows over (or instead of) the helper's picture: nothing while it runs; a card for the
/// empty, paused, starting, not-responding and ended states. It takes clicks only where it shows something, so a
/// running helper gets every click.
final class RemoteLayerStatusView: NSView {
    var onStart: (() -> Void)?
    var onForceQuit: (() -> Void)?
    /// A helper the person chose in the empty pane's open panel.
    var onChoose: ((URL) -> Void)?

    private let card = NSStackView()
    private let symbol = NSImageView()
    private let spinner = StatusIndicatorView.spinner()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "", target: nil, action: nil)
    private let banner = NSTextField(labelWithString: "")
    private var dims = false
    private var primaryAction: (() -> Void)?
    private(set) var shownState = "running"

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        card.orientation = .vertical
        card.alignment = .centerX
        card.spacing = 10
        card.translatesAutoresizingMaskIntoConstraints = false
        symbol.symbolConfiguration = .init(pointSize: TypeScale.title * 2, weight: .regular)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        title.font = Typography.system(size: TypeScale.title, weight: .semibold)
        title.alignment = .center
        detail.font = Typography.system(size: TypeScale.detail)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        detail.preferredMaxLayoutWidth = 340
        primary.bezelStyle = .push
        primary.keyEquivalent = "\r"
        primary.target = self
        primary.action = #selector(primaryPressed)
        for view in [symbol, spinner, title, detail, primary] as [NSView] { card.addArrangedSubview(view) }
        card.setCustomSpacing(14, after: detail)
        addSubview(card)
        banner.font = Typography.system(size: TypeScale.caption, weight: .medium)
        banner.textColor = .white
        banner.drawsBackground = true
        banner.backgroundColor = .systemRed.withAlphaComponent(0.85)
        banner.isHidden = true
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.lineBreakMode = .byTruncatingTail
        addSubview(banner)
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
            banner.leadingAnchor.constraint(equalTo: leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: trailingAnchor),
            banner.topAnchor.constraint(equalTo: topAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 20),
            spinner.heightAnchor.constraint(equalToConstant: 20),
        ])
        setAccessibilityIdentifier("cmux.remote-layer.status")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Clicks reach the helper unless a card shows (the banner never takes them).
    override func hitTest(_ point: NSPoint) -> NSView? {
        card.isHidden ? nil : super.hitTest(point)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !card.isHidden else { return }
        let tokens = themeScope.tokens
        // Over a hung helper's last picture: dimmed, so it reads as not live. Elsewhere the pane's own background.
        let background = NSColor(srgbRed: tokens.contentBackground.red, green: tokens.contentBackground.green,
                                 blue: tokens.contentBackground.blue, alpha: dims ? 0.78 : 1)
        background.setFill()
        bounds.fill()
    }

    func show(_ phase: RemoteLayerPaneSession.Phase, name: String) {
        banner.isHidden = true
        spinner.spin(false)
        spinner.isHidden = true
        symbol.isHidden = false
        primary.isHidden = false
        dims = false
        switch phase {
        case .running:
            shownState = "running"
            card.isHidden = true
        case .empty:
            shownState = "empty"
            present(symbol: "rectangle.dashed", title: RemoteLayerStrings.emptyTitle, detail: RemoteLayerStrings.emptyDetail,
                    primary: RemoteLayerStrings.chooseHelper) { [weak self] in self?.choose() }
        case .paused:
            shownState = "paused"
            present(symbol: "play.rectangle", title: name, detail: RemoteLayerStrings.pausedDetail,
                    primary: RemoteLayerStrings.start(name)) { [weak self] in self?.onStart?() }
        case .starting:
            shownState = "starting"
            present(symbol: nil, title: RemoteLayerStrings.starting(name), detail: "", primary: nil, action: nil)
            spinner.isHidden = false
            spinner.spin(true)
        case .notResponding:
            shownState = "not_responding"
            dims = true
            present(symbol: "hourglass", title: RemoteLayerStrings.notResponding(name), detail: RemoteLayerStrings.notRespondingDetail,
                    primary: RemoteLayerStrings.forceQuit) { [weak self] in self?.onForceQuit?() }
        case .ended(let reason, let crashed):
            shownState = crashed ? "crashed" : "ended"
            present(symbol: crashed ? "exclamationmark.triangle" : "stop.circle",
                    title: crashed ? RemoteLayerStrings.crashed(name) : RemoteLayerStrings.quit(name),
                    detail: crashed ? RemoteLayerStrings.crashedDetail(reason) : RemoteLayerStrings.quitDetail,
                    primary: RemoteLayerStrings.reopen) { [weak self] in self?.onStart?() }
        }
        needsDisplay = true
    }

    /// A helper's non-fatal error, over its picture until the pane's state changes.
    func showError(_ message: String) {
        banner.stringValue = "  " + message
        banner.isHidden = false
    }

    private func present(symbol name: String?, title text: String, detail detailText: String, primary label: String?,
                         action: (() -> Void)?) {
        card.isHidden = false
        if let name {
            symbol.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            symbol.contentTintColor = name == "exclamationmark.triangle" ? .systemOrange : .secondaryLabelColor
        } else {
            symbol.isHidden = true
        }
        title.stringValue = text
        detail.stringValue = detailText
        detail.isHidden = detailText.isEmpty
        primary.title = label ?? ""
        primary.isHidden = label == nil
        primaryAction = action
    }

    @objc private func primaryPressed() { primaryAction?() }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [.application, .unixExecutable]
        panel.message = RemoteLayerStrings.chooseMessage
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { self?.onChoose?(url) }
        }
    }
}
