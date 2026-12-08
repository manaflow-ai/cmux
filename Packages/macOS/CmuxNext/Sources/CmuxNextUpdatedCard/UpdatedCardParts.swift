import AppKit
import CmuxNextDesign
import CmuxNextUpdater

/// A text link in the update surfaces ("What's New", "Other builds", "See all changes →"): secondary
/// ink at rest, primary with the hover fill under the pointer; a press changes only the fill.
@MainActor
final class UpdatedCardLink: ClickableButton {
    private lazy var hover = ChromeHover(self, behindContent: true)
    var onPress: (() -> Void)?
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            setAccessibilityLabel(text)
            refresh()
        }
    }

    static var font: NSFont { Typography.cardButton }
    static var height: CGFloat { ceil(font.boundingRectForFont.height) + Metrics.space1 }
    var fittingWidth: CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: Self.font]).width) + 2 * Metrics.space1
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        refusesFirstResponder = true
        target = self
        action = #selector(pressed)
        setAccessibilityRole(.button)
        hover.followPointer(onChange: { [weak self] in self?.refresh() })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func pressed() { onPress?() }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func refresh() {
        performWithTheme {
            let lit = hover.state.hovering || hover.state.pressed
            attributedTitle = NSAttributedString(string: text, attributes: [.font: Self.font,
                                                                             .foregroundColor: lit ? Palette.textPrimary : Palette.textSecondary])
        }
        hover.refresh(animated: false)
    }

    override func layout() {
        super.layout()
        hover.cornerRadius = Metrics.buttonCornerRadius
        refresh()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    override func mouseDown(with event: NSEvent) {
        hover.state.pressed = true
        super.mouseDown(with: event)
        hover.state.pressed = false
    }
}

/// The verified notes of every build an update spans (the index kept on disk first, then the
/// network's), newest first, for the card's change line and the popovers' lists: skipped nightlies
/// included.
@MainActor
final class UpdateSpanNotes {
    private var key = ""
    private var task: Task<Void, Never>?
    private(set) var notes: [ReleaseNotes] = []

    /// Loads `changelog`'s builds once per span; `onLoad` runs when notes arrive.
    func load(_ changelog: UpdateHighlights.Changelog, from store: ReleaseNotesStore?, onLoad: @escaping @MainActor () -> Void) {
        let key = "\(changelog.from)..\(changelog.to)"
        guard key != self.key, let store else { return }
        self.key = key
        notes = []
        task?.cancel()
        // task-owner: this loader's; replaced by the next span, cancelled with its island.
        // main-hop-allow: once per update span; the reads await the notes store off the main actor, and the
        // main actor only keeps the list and redraws the card's lines once.
        task = Task { @MainActor [weak self] in
            var index = await store.cachedIndex()
            let needsFetch = index.isEmpty
                || !index.contains(where: { $0.shortVersion == changelog.to })
                || UpdatedCardText.spanBuilds(in: index, of: changelog).isEmpty
            if needsFetch { index = await store.index() }
            var notes: [ReleaseNotes] = []
            for build in UpdatedCardText.spanBuilds(in: index, of: changelog) {
                if let one = await store.notes(for: build) { notes.append(one) }
            }
            guard let self, !Task.isCancelled, self.key == key, !notes.isEmpty else { return }
            self.notes = notes
            onLoad()
        }
    }

    func cancel() { task?.cancel() }
}
