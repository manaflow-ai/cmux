import AppKit
import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextUpdater

/// Callbacks that trigger real sidebar card states in the active window's live sidebar.
@MainActor
public struct SidebarCardLiveActions {
    public var showUpdated: () -> Void
    public var showStaged: () -> Void
    public var showAvailable: () -> Void
    public var showNewest: () -> Void
    public var showTip: () -> Void
    public var showStar: () -> Void
    public var clearAll: () -> Void

    public init(showUpdated: @escaping () -> Void, showStaged: @escaping () -> Void,
                showAvailable: @escaping () -> Void, showNewest: @escaping () -> Void,
                showTip: @escaping () -> Void, showStar: @escaping () -> Void,
                clearAll: @escaping () -> Void) {
        self.showUpdated = showUpdated
        self.showStaged = showStaged
        self.showAvailable = showAvailable
        self.showNewest = showNewest
        self.showTip = showTip
        self.showStar = showStar
        self.clearAll = clearAll
    }
}

/// Static `SidebarUpdateSurfaces` provider for the Sidebar Cards Playground so every real
/// `SidebarView` mounts real native `UpdatedCardView`, `UpdatedNotesView`, and
/// `UpdateReadyHighlightsView` surfaces synchronously with sample data.
@MainActor
final class StaticSidebarUpdateSurfaces: SidebarUpdateSurfaces {
    private let updatedText: UpdatedCardText
    private let readyText: UpdatedCardText

    init(updated: UpdatedCardText, ready: UpdatedCardText? = nil) {
        self.updatedText = updated
        self.readyText = ready ?? updated
    }

    func island(_ kind: SidebarUpdateSurfaceKind) -> any SidebarSurfaceIsland {
        switch kind {
        case .updated:
            UpdatedIsland(text: updatedText)
        case .updatedNotes:
            NotesIsland(text: updatedText)
        case .ready:
            ReadyIsland(text: readyText)
        }
    }

    @MainActor
    private final class UpdatedIsland: SidebarSurfaceIsland {
        private let card = UpdatedCardView()
        var view: NSView { card }
        var onHeightChange: (() -> Void)?
        var onAction: (() -> Void)?
        var onDismiss: (() -> Void)?
        var onDrag: ((SidebarCardDrag) -> Void)? {
            get { card.onDrag }
            set { card.onDrag = newValue }
        }
        var contentHeight: CGFloat { contentHeight(width: card.bounds.width) }
        func contentHeight(width: CGFloat) -> CGFloat { width <= 0 ? 0 : card.fittingHeight(width: width) }
        var titleLineMid: CGFloat { card.titleLineMid }
        var contentSettled: Bool { true }
        var paintsOwnGlass: Bool { false }

        init(text: UpdatedCardText) {
            card.text = text
            card.onResize = { [weak self] in self?.onHeightChange?() }
        }

        func close() {}
        func setPlace(_ place: SidebarCardPlace) { card.place = place }
    }

    @MainActor
    private final class NotesIsland: SidebarSurfaceIsland {
        private let notes = UpdatedNotesView()
        var view: NSView { notes }
        var onHeightChange: (() -> Void)?
        var onAction: (() -> Void)?
        var onDismiss: (() -> Void)?
        var contentWidth: CGFloat { 340 }
        var contentHeight: CGFloat { notes.fittingHeight(width: contentWidth) }
        var contentSettled: Bool { true }
        var paintsOwnGlass: Bool { false }

        init(text: UpdatedCardText) {
            notes.text = text
            notes.onOpen = { [weak self] _ in self?.onAction?() }
            notes.onOtherBuilds = { [weak self] in self?.onAction?() }
        }

        func close() {}
    }

    @MainActor
    private final class ReadyIsland: SidebarSurfaceIsland {
        private let ready = UpdateReadyHighlightsView()
        var view: NSView { ready }
        var onHeightChange: (() -> Void)?
        var onAction: (() -> Void)?
        var onDismiss: (() -> Void)?
        var contentWidth: CGFloat { ready.preferredWidth }
        var contentHeight: CGFloat { ready.fittingHeight(width: contentWidth) }
        var contentSettled: Bool { true }
        var paintsOwnGlass: Bool { false }

        init(text: UpdatedCardText) {
            ready.text = text
            ready.onOpen = { [weak self] _ in self?.onAction?() }
            ready.onHeightChange = { [weak self] in self?.onHeightChange?() }
        }

        func close() {}
    }
}

/// Selectable row button in the Sidebar Cards Playground's left specimen list.
@MainActor
final class SidebarCardsPlaygroundRowButton: NSControl {
    let index: Int
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let categoryLabel = ChromeLabel(labelWithString: "")
    var isChosen = false { didSet { needsDisplay = true } }

    init(index: Int, title: String, category: String) {
        self.index = index
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = Metrics.buttonCornerRadius
        layer?.cornerCurve = .continuous
        titleLabel.stringValue = title
        titleLabel.font = Typography.system(.default, size: 12, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        categoryLabel.stringValue = category
        categoryLabel.font = Typography.caption
        categoryLabel.textColor = .secondaryLabelColor
        addSubview(titleLabel)
        addSubview(categoryLabel)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        titleLabel.frame = NSRect(x: 10, y: 5, width: max(0, bounds.width - 20), height: 16)
        categoryLabel.frame = NSRect(x: 10, y: 22, width: max(0, bounds.width - 20), height: 14)
    }

    override func updateLayer() {
        layer?.backgroundColor = (isChosen ? NSColor.controlAccentColor.withAlphaComponent(0.18) : NSColor.clear).cgColor
    }

    override func mouseDown(with event: NSEvent) {
        if let action { sendAction(action, to: target) }
    }
}
