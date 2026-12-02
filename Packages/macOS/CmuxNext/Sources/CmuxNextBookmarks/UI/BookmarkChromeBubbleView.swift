import AppKit
import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextIcons

/// The bookmark star bubble as Chrome 156 draws it in a browser pane with the standard look (bookmark_bubble_view.cc;
/// measured on Chrome 156.0.8078.80, lane R reference `B-star-bubble`, light and dark, 2x): a 448 x 224 opaque card
/// with the page's image well, "Bookmark added" and Close, Name and Folder, then Remove (tonal) and Done (filled).
/// Chrome's sign-in footer is a Google service and is not drawn (as the omnibox's AI Mode chip). The Folder menu ends
/// with Chrome's "Choose another folder…", which opens the bookmark manager on this bookmark (cmux's More…).
final class BookmarkChromeBubbleView: NSView {
    /// Chrome's numbers, in points (the reference is 2x: px / 2), from the card's top left.
    enum Chrome {
        static let size = CGSize(width: 448, height: 224)
        static let inset: CGFloat = 20
        static let wellSide: CGFloat = 108
        static let wellRadius: CGFloat = 8
        static let faviconSide: CGFloat = 16
        /// Title, Name and Folder labels start here.
        static let labelLeading: CGFloat = 148
        static let titleCapTop: CGFloat = 26.5
        static let closeCenter = CGPoint(x: 419.75, y: 30.75)
        static let closeSize: CGFloat = 24
        static let closeIcon: CGFloat = 16
        static let fieldLeading: CGFloat = 200
        static let nameTop: CGFloat = 60
        static let folderTop: CGFloat = 108
        static let buttonsTop: CGFloat = 168
    }

    private let model: BookmarkEditModel
    private let well = NSView()
    private let favicon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let nameLabel = NSTextField(labelWithString: BookmarkStrings.name)
    private let folderLabel = NSTextField(labelWithString: BookmarkStrings.folder)
    let nameBox = ChromeFieldBox()
    let folderBox = ChromeComboBox(identifier: "cmux.bookmarks.edit.folder")
    let closeButton = ChromeImageButton(icon: .browserToolbarClose, size: Chrome.closeIcon, label: BookmarkStrings.close,
                                        id: "cmux.bookmarks.edit.close")
    let removeButton = ChromePillButton(title: BookmarkStrings.remove, style: .tonal, identifier: "cmux.bookmarks.edit.remove")
    let doneButton = ChromePillButton(title: BookmarkStrings.done, style: .filled, identifier: "cmux.bookmarks.edit.done")

    init(model: BookmarkEditModel, image: NSImage?) {
        self.model = model
        super.init(frame: CGRect(origin: .zero, size: Chrome.size))
        wantsLayer = true
        layer?.cornerRadius = ChromeBubbleMetrics.bubbleRadius // radius-allow: Chrome's bubble corner (kDialogRadius)
        layer?.cornerCurve = .circular
        layer?.masksToBounds = true
        well.wantsLayer = true
        well.layer?.cornerRadius = Chrome.wellRadius // radius-allow: Chrome's bookmark image well corner
        well.layer?.borderWidth = 1
        favicon.image = image ?? .icon(.tabBrowser, size: Chrome.faviconSide)
        favicon.imageScaling = .scaleProportionallyUpOrDown
        well.addSubview(favicon)
        titleLabel.stringValue = model.isNew ? BookmarkStrings.added : BookmarkStrings.editTitle
        titleLabel.font = ChromeBubbleMetrics.titleFont
        for label in [nameLabel, folderLabel] { label.font = ChromeBubbleMetrics.font }
        nameBox.field.stringValue = model.title
        nameBox.field.setAccessibilityLabel(BookmarkStrings.name)
        nameBox.field.setAccessibilityIdentifier("cmux.bookmarks.edit.name")
        nameBox.onChange = { [weak model] text in model?.title = text }
        nameBox.onSubmit = { [weak model] in model?.onDone() }
        folderBox.choices = model.folders.map { ChromeComboBox.Choice(title: $0.title, indent: $0.depth) }
        folderBox.selectedIndex = model.folders.firstIndex { $0.id == model.folder } ?? 0
        folderBox.setAccessibilityLabel(BookmarkStrings.folder)
        folderBox.onChoose = { [weak model] index in
            guard let model, model.folders.indices.contains(index) else { return }
            model.folder = model.folders[index].id
        }
        folderBox.extraRows = [(BookmarkStrings.chooseAnotherFolder, { [weak model] in model?.onMore() })]
        closeButton.ink = { ChromeBubbleColors.current.onSurfaceSubtle }
        for (button, action) in [(closeButton as NSButton, #selector(doneClicked)), (removeButton, #selector(removeClicked)),
                                 (doneButton, #selector(doneClicked))] {
            button.target = self
            button.action = action
        }
        doneButton.keyEquivalent = "\r"
        for view in [well, titleLabel, closeButton, nameLabel, nameBox, folderLabel, folderBox, removeButton, doneButton] as [NSView] {
            addSubview(view)
        }
        // Tab: Name, Folder, Remove, Done, Close (Chrome's focus order).
        nameBox.field.nextKeyView = folderBox
        folderBox.nextKeyView = removeButton
        removeButton.nextKeyView = doneButton
        doneButton.nextKeyView = closeButton
        closeButton.nextKeyView = nameBox.field
        setAccessibilityIdentifier("cmux.bookmarks.edit.chrome")
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    /// The name the bubble shows: a page title that arrived while it was open (``BookmarkEditBubble``).
    func showTitle(_ title: String) {
        if nameBox.field.stringValue != title { nameBox.field.stringValue = title }
    }

    /// The Name field takes the keyboard with its text selected (Chrome's bubble opens so).
    func focusName() {
        guard let window else { return }
        FocusRoute(.person, "the bookmark bubble opened (star)").moveKeyboard(in: window, to: nameBox.field)
        nameBox.field.currentEditor()?.selectAll(nil)
        nameBox.applyColors()
    }

    @objc private func doneClicked() {
        model.title = nameBox.field.stringValue
        model.onDone()
    }

    @objc private func removeClicked() { model.onRemove() }

    override func layout() {
        super.layout()
        let inset = Chrome.inset
        well.frame = CGRect(x: inset, y: inset, width: Chrome.wellSide, height: Chrome.wellSide)
        let side = Chrome.faviconSide
        favicon.frame = CGRect(x: (Chrome.wellSide - side) / 2, y: (Chrome.wellSide - side) / 2, width: side, height: side)
        // A label's text sits 2 pt inside its frame; the cap top is the font's ascender less its cap height below the frame top.
        let titleFont = ChromeBubbleMetrics.titleFont
        let titleHeight = ceil(titleLabel.intrinsicContentSize.height)
        titleLabel.frame = CGRect(x: Chrome.labelLeading - 2, y: Chrome.titleCapTop - (titleFont.ascender - titleFont.capHeight),
                                  width: Chrome.closeCenter.x - Chrome.closeSize / 2 - Chrome.labelLeading, height: titleHeight)
        closeButton.frame = CGRect(x: Chrome.closeCenter.x - Chrome.closeSize / 2, y: Chrome.closeCenter.y - Chrome.closeSize / 2,
                                   width: Chrome.closeSize, height: Chrome.closeSize)
        // The fields start at Chrome's 200, or later when a label is wider (another language): 16 after the wider label.
        let labelWidth = max(nameLabel.intrinsicContentSize.width, folderLabel.intrinsicContentSize.width) - 4
        let fieldLeading = max(Chrome.fieldLeading, ceil(Chrome.labelLeading + labelWidth + 16))
        let fieldWidth = bounds.width - inset - fieldLeading
        let height = ChromeBubbleMetrics.fieldHeight
        nameBox.frame = CGRect(x: fieldLeading, y: Chrome.nameTop, width: fieldWidth, height: height)
        folderBox.frame = CGRect(x: fieldLeading, y: Chrome.folderTop, width: fieldWidth, height: height)
        for (label, box) in [(nameLabel, nameBox as NSView), (folderLabel, folderBox)] {
            let labelHeight = ceil(label.intrinsicContentSize.height)
            label.frame = CGRect(x: Chrome.labelLeading - 2, y: (box.frame.midY - labelHeight / 2).rounded(),
                                 width: fieldLeading - Chrome.labelLeading - 4, height: labelHeight)
        }
        // Remove and Done are the same width (the wider title's), Done at the right edge.
        let buttonWidth = max(removeButton.naturalWidth, doneButton.naturalWidth)
        let right = bounds.width - inset
        doneButton.frame = CGRect(x: right - buttonWidth, y: Chrome.buttonsTop, width: buttonWidth, height: ChromeBubbleMetrics.buttonHeight)
        removeButton.frame = CGRect(x: doneButton.frame.minX - ChromeBubbleMetrics.buttonGap - buttonWidth, y: Chrome.buttonsTop,
                                    width: buttonWidth, height: ChromeBubbleMetrics.buttonHeight)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    func applyColors() {
        performWithTheme {
            let colors = ChromeBubbleColors.current
            // The field editor's caret and selection follow the bubble's light or dark look (Chrome: #B3D7FF / #3F638B).
            appearance = NSAppearance(named: colors.dark ? .darkAqua : .aqua)
            layer?.backgroundColor = colors.surface.cgColor
            well.layer?.backgroundColor = colors.wellFill.cgColor
            well.layer?.borderColor = colors.wellBorder.cgColor
            favicon.contentTintColor = colors.onSurfaceSubtle
            titleLabel.textColor = colors.onSurface
            nameLabel.textColor = colors.onSurface
            folderLabel.textColor = colors.onSurface
            nameBox.applyColors()
            folderBox.needsDisplay = true
            closeButton.applyColors()
            removeButton.applyColors()
            doneButton.applyColors()
        }
    }
}
