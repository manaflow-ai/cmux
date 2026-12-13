public import AppKit
public import CmuxNextBrowserCore
public import CmuxNextDesign

public extension BrowserProfileCreateCard {
    /// Presents a new profile dialog on `host`, guarding against double submission and post-dismiss callbacks.
    @discardableResult
    static func present(
        on host: WindowOverlayHost,
        defaultName: String,
        initialColor: GroupColor?,
        assetImage: @escaping (String, CGFloat) -> NSImage?,
        onPickMoreIcons: @escaping (BrowserProfileCreateCard, NSView, String?) -> Void,
        onCreate: @escaping (Result) -> Void,
        onDismiss: @escaping () -> Void
    ) -> BrowserProfileCreateCard {
        let card = BrowserProfileCreateCard(
            defaultName: defaultName,
            initialColor: initialColor,
            closeImage: NSImage.icon(.actionClose, size: 12)
        )
        card.assetImage = assetImage
        let handle = host.present(card, options: .dialog())
        var isDismissed = false
        var submitted = false
        card.onCancel = { [weak handle] in handle?.dismiss() }
        card.onPickMoreIcons = { [weak card] anchorView, currentIcon in
            guard let card, !isDismissed else { return }
            onPickMoreIcons(card, anchorView, currentIcon)
        }
        card.onCreate = { [weak handle] result in
            guard !submitted, !isDismissed else { return }
            submitted = true
            handle?.dismiss()
            onCreate(result)
        }
        handle.onDismiss = {
            isDismissed = true
            onDismiss()
        }
        card.focusField()
        return card
    }
}

/// Subtle secondary caption link button ("More…") for opening the full icon picker.
@MainActor
final class ProfileLinkButton: ClickableButton {
    private var isHovered = false { didSet { refreshAppearance() } }
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        focusRingType = .none
        font = Typography.caption
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(title: String) {
        self.title = title
        refreshAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refreshAppearance() }

    private func refreshAppearance() {
        performWithTheme {
            let ink = isHovered ? Palette.textPrimary : Palette.textSecondary
            attributedTitle = NSAttributedString(string: title, attributes: [.font: Typography.caption, .foregroundColor: ink])
        }
    }
}

public extension BrowserProfileBadge {
    /// One menu item per profile, titled by its name, with a uniform 16 pt leading image slot.
    @MainActor
    static func menuItems(_ profiles: [BrowserProfileRecord], asset: (String?) -> NSImage? = { _ in nil },
                          run: @escaping @MainActor (BrowserProfileRecord) -> Void) -> [NSMenuItem] {
        profiles.map { record in
            let item = NSMenuItem(title: record.name, action: #selector(ActionMenuClosure.run), keyEquivalent: "")
            let target = ActionMenuClosure { run(record) }
            item.target = target
            item.representedObject = target
            item.image = asset(record.icon) ?? menuIconImage(record.icon)
            return item
        }
    }
}

/// Keeps a closure alive as a menu item's target.
public final class ActionMenuClosure: NSObject {
    private let body: @MainActor () -> Void

    public init(_ body: @escaping @MainActor () -> Void) {
        self.body = body
    }

    @MainActor @objc public func run() { body() }
}
