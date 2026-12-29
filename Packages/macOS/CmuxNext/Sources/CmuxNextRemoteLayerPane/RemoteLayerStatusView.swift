import AppKit
import CmuxNextDesign
import UniformTypeIdentifiers

/// What an any-content pane shows over (or instead of) the helper's picture: nothing while it runs; a card for the
/// empty, paused, starting, not-responding and ended states. It takes clicks only where it shows something, so a
/// running helper gets every click.
final class RemoteLayerStatusView: NSView {
    var onStart: (() -> Void)?
    var onForceQuit: (() -> Void)?
    /// Add on a blocked helper's card: cmux's approval card asks the person.
    var onAdd: (() -> Void)?
    /// Use This Build on the Preview strip, with the event that pressed it (the app checks it is the person's).
    var onUseBuild: ((NSEvent?) -> Void)?
    /// A helper the person chose in the empty pane's open panel.
    var onChoose: ((URL) -> Void)?

    private let card = NSStackView()
    private let symbol = NSImageView()
    private var cachedSymbols: [String: NSImage] = [:]
    var resolveSymbol: @MainActor (String) -> NSImage? = { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    private let spinner = StatusIndicatorView.spinner()
    private let title = NSTextField(labelWithString: "")
    let detail = SpokenLabel(wrappingLabelWithString: "")
    let primary = NSButton(title: "", target: nil, action: nil)
    private let banner = NSTextField(labelWithString: "")
    /// The Preview strip, along the pane's top over the helper's picture: cmux's own view, which the helper cannot
    /// draw over or hide.
    let previewStrip = NSStackView()
    let previewLabel = NSTextField(wrappingLabelWithString: "")
    let previewUse = NSButton(title: "", target: nil, action: nil)
    private static let previewEyeImage: NSImage = NSImage(systemSymbolName: "eye", accessibilityDescription: nil) ?? NSImage()
    private let previewIcon = NSImageView(image: RemoteLayerStatusView.previewEyeImage)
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
        title.font = Typography.system(size: TypeScale.title, weight: TypeScale.emphasis)
        title.alignment = .center
        detail.font = Typography.system(size: TypeScale.detail)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        detail.preferredMaxLayoutWidth = 340
        primary.bezelStyle = .push
        primary.target = self
        primary.action = #selector(primaryPressed)
        for view in [symbol, spinner, title, detail, primary] as [NSView] { card.addArrangedSubview(view) }
        card.setCustomSpacing(14, after: detail)
        addSubview(card)
        banner.font = Typography.system(size: TypeScale.caption, weight: TypeScale.emphasis)
        banner.textColor = .white
        banner.drawsBackground = true
        banner.backgroundColor = .systemRed.withAlphaComponent(0.85)
        banner.isHidden = true
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.lineBreakMode = .byTruncatingTail
        addSubview(banner)
        previewLabel.stringValue = RemoteLayerStrings.previewNotice
        previewLabel.font = Typography.system(size: TypeScale.caption)
        previewLabel.textColor = .secondaryLabelColor
        previewIcon.contentTintColor = .secondaryLabelColor
        previewIcon.symbolConfiguration = .init(pointSize: TypeScale.caption, weight: .regular)
        previewIcon.setContentHuggingPriority(.required, for: .horizontal)
        // A narrow pane wraps the notice (it says what Preview withholds, and of a build that is not sealed what using
        // it leaves as it is), never cuts it; the button keeps its title.
        previewLabel.maximumNumberOfLines = 0
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewUse.title = RemoteLayerStrings.previewUse
        previewUse.bezelStyle = .push
        previewUse.controlSize = .small
        previewUse.target = self
        previewUse.action = #selector(usePressed)
        previewUse.setAccessibilityIdentifier("cmux.remote-layer.preview.use")
        primary.setAccessibilityIdentifier("cmux.remote-layer.status.primary")
        previewUse.setContentCompressionResistancePriority(.required, for: .horizontal)
        previewStrip.orientation = .horizontal
        previewStrip.spacing = 8
        previewStrip.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 6)
        previewStrip.alignment = .centerY
        // A quiet header in the window's own look, light or dark: a bar like a title bar's, a hairline under it.
        let ground = NSBox()
        ground.boxType = .custom
        ground.borderWidth = 0
        ground.fillColor = .windowBackgroundColor
        let rule = NSBox()
        rule.boxType = .separator
        for view in [ground, rule] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            previewStrip.addSubview(view, positioned: .below, relativeTo: nil)
        }
        NSLayoutConstraint.activate([
            ground.leadingAnchor.constraint(equalTo: previewStrip.leadingAnchor),
            ground.trailingAnchor.constraint(equalTo: previewStrip.trailingAnchor),
            ground.topAnchor.constraint(equalTo: previewStrip.topAnchor),
            ground.bottomAnchor.constraint(equalTo: previewStrip.bottomAnchor),
            rule.leadingAnchor.constraint(equalTo: previewStrip.leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: previewStrip.trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: previewStrip.bottomAnchor),
        ])
        previewStrip.addArrangedSubview(previewIcon)
        previewStrip.addArrangedSubview(previewLabel)
        previewStrip.addArrangedSubview(previewUse)
        previewStrip.translatesAutoresizingMaskIntoConstraints = false
        previewStrip.isHidden = true
        previewStrip.setAccessibilityIdentifier("cmux.remote-layer.preview")
        addSubview(previewStrip)
        NSLayoutConstraint.activate([
            previewStrip.leadingAnchor.constraint(equalTo: leadingAnchor),
            previewStrip.trailingAnchor.constraint(equalTo: trailingAnchor),
            previewStrip.topAnchor.constraint(equalTo: topAnchor),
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

    /// Clicks reach the helper unless a card shows (the banner never takes them). In Preview the whole pane takes
    /// them, so none reaches the helper; the strip's button gets its own.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if !previewStrip.isHidden { return super.hitTest(point) ?? self }
        return card.isHidden ? nil : super.hitTest(point)
    }

    /// Whether the card or the Preview strip is drawn at `point`: the helper's picture shows elsewhere.
    func covers(_ point: NSPoint) -> Bool {
        !card.isHidden || (!previewStrip.isHidden && previewStrip.frame.contains(point))
    }

    struct PreviewRoomKey: Equatable {
        let width: CGFloat
        let spacing: CGFloat
        let insetLeft: CGFloat
        let insetRight: CGFloat
        let buttonTitle: String
        let scale: CGFloat
    }

    private(set) var cachedPreviewRoomKey: PreviewRoomKey?
    private var hasShownPreview = false

    /// The notice wraps at the room the strip leaves it beside the button.
    override func layout() {
        if !previewStrip.isHidden {
            let insets = previewStrip.edgeInsets
            let key = PreviewRoomKey(
                width: bounds.width,
                spacing: previewStrip.spacing,
                insetLeft: insets.left,
                insetRight: insets.right,
                buttonTitle: previewUse.title,
                scale: window?.backingScaleFactor ?? 2
            )
            if cachedPreviewRoomKey != key {
                cachedPreviewRoomKey = key
                let room = max(0, bounds.width - insets.left - insets.right - 2 * previewStrip.spacing - previewIcon.intrinsicContentSize.width - previewUse.intrinsicContentSize.width)
                if previewLabel.preferredMaxLayoutWidth != room {
                    previewLabel.preferredMaxLayoutWidth = room
                    previewLabel.invalidateIntrinsicContentSize()
                }
            }
        }
        super.layout()
    }

    /// Shows or hides the Preview strip. `notSealed`: the build's code is not sealed (``RemoteLayerCode/sealed``), so
    /// the notice says before the person's Use This Build that cmux will go on asking at each start. The button is
    /// named with what it acts on: read aloud alone, "Use This Build" says nothing of which build or what it gives.
    func showPreview(_ shown: Bool, notSealed: Bool = false) {
        let nextNotSealed = shown && notSealed
        if hasShownPreview, shownPreview == shown, shownPreviewNotSealed == nextNotSealed { return }
        hasShownPreview = true
        if previewStrip.isHidden != !shown { previewStrip.isHidden = !shown }
        shownPreview = shown
        shownPreviewNotSealed = nextNotSealed
        let nextNotice = notSealed ? RemoteLayerStrings.previewNoticeNotSealed : RemoteLayerStrings.previewNotice
        if previewLabel.stringValue != nextNotice { previewLabel.stringValue = nextNotice }
        previewUse.setAccessibilityLabel(previewUse.title)
        previewUse.setAccessibilityHelp(nextNotice)
        cachedPreviewRoomKey = nil
        needsLayout = true
    }

    private(set) var shownPreview = false
    private(set) var shownPreviewNotSealed = false

    @objc private func usePressed() { onUseBuild?(NSApp.currentEvent) }

    override func draw(_ dirtyRect: NSRect) {
        guard !card.isHidden else { return }
        // Over a hung helper's last picture: dimmed, so it reads as not live. Elsewhere the pane's own background.
        let background = themeScope.tokens.contentBackground.nsColor
        (dims ? background.withAlphaComponent(0.78) : background).setFill()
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
        case .blocked(let block):
            shownState = "blocked_" + block.code
            showBlocked(block, name: name)
        }
        needsDisplay = true
    }

    /// A helper cmux does not show: Add for one the person has not added; Show Once for one they added whose code is
    /// not sealed; for unsigned code nothing to add, so Choose Helper.
    private func showBlocked(_ block: RemoteLayerHelperBlock, name: String) {
        switch block {
        case .notAdded:
            present(symbol: "lock.shield", title: RemoteLayerStrings.notAdded(name), detail: RemoteLayerStrings.notAddedDetail,
                    primary: RemoteLayerStrings.add) { [weak self] in self?.onAdd?() }
        case .notSealed:
            present(symbol: "lock.shield", title: RemoteLayerStrings.notSealed(name), detail: RemoteLayerStrings.notSealedDetail,
                    primary: RemoteLayerStrings.showOnce) { [weak self] in self?.onAdd?() }
        case .notSigned:
            present(symbol: "xmark.shield", title: RemoteLayerStrings.notSigned(name), detail: RemoteLayerStrings.notSignedDetail,
                    primary: RemoteLayerStrings.chooseHelper) { [weak self] in self?.choose() }
        case .notAllowedSource:
            present(symbol: "lock.shield", title: RemoteLayerStrings.notAllowedSource(name),
                    detail: RemoteLayerStrings.notAllowedSourceDetail, primary: nil, action: nil)
        }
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
            let image = cachedSymbol(named: name)
            if symbol.image !== image { symbol.image = image }
            symbol.contentTintColor = name == "exclamationmark.triangle" ? .systemOrange : .secondaryLabelColor
        } else {
            symbol.isHidden = true
        }
        title.stringValue = text
        detail.stringValue = Self.keepingCommandsWhole(detailText)
        detail.spoken = detailText
        detail.isHidden = detailText.isEmpty
        primary.title = label ?? ""
        primary.isHidden = label == nil
        // Named for assistive apps by what it says and, as its help, by the card's title, which names the helper:
        // "Show Once…" read alone says nothing of what is shown.
        primary.setAccessibilityLabel(label)
        primary.setAccessibilityHelp(label == nil ? nil : text)
        primaryAction = action
    }

    private func cachedSymbol(named name: String) -> NSImage? {
        if let cached = cachedSymbols[name] { return cached }
        guard let image = resolveSymbol(name) else { return nil }
        cachedSymbols[name] = image
        return image
    }

    @objc private func primaryPressed() { primaryAction?() }

    /// The commands a status names, which every language keeps as written (the strings' comments say so).
    static let commands = ["codesign --sign -", "codesign --options runtime"]
    private static let unbreakableCommands: [(raw: String, whole: String)] = commands.map { command in
        (command, command.replacingOccurrences(of: " ", with: "\u{00A0}").replacingOccurrences(of: "-", with: "-\u{2060}"))
    }

    /// `text` with each command it names drawn as one unbreakable word: a line breaks before or after the command,
    /// never at its spaces or hyphens ("codesign --" / "sign -" read as two other commands). What is read aloud
    /// stays the plain text.
    static func keepingCommandsWhole(_ text: String) -> String {
        unbreakableCommands.reduce(text) { text, pair in
            text.replacingOccurrences(of: pair.raw, with: pair.whole)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [.application, .unixExecutable]
        panel.message = RemoteLayerStrings.chooseMessage
        guard let window else { return }
        // task-owner: the open panel's sheet; it ends when the person chooses or cancels.
        Task { [weak self] in
            guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return }
            self?.onChoose?(url)
        }
    }
}

/// A label that draws its text with the characters that keep a command on one line, but is read aloud as the plain
/// text (a text field's accessibility value is its drawn string, and a value set on it is not kept).
final class SpokenLabel: NSTextField {
    var spoken: String?

    override func accessibilityValue() -> String? { spoken ?? super.accessibilityValue() }
}
