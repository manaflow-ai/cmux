import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// The harness step's setup for a harness that is not signed in (outputs/2026-12-09-chief-onboarding-harnesses,
/// A Tiles `.setup-row`): two rows under the cards, 10 points of padding above and below each, a hairline between
/// them (the card draws it at ``split``). Row 1 installs the CLI; row 2 signs in, with the ways as segments when
/// there are two, one grey line, a key field for a key, and the row's button. Each row starts with its number in a
/// 20 point circle (a check once done). While a step runs, a small spinner and Cancel take the button's place.
final class HomeChiefOnboardingSetupView: NSView {
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }

    private let installNumber = Number(text: "1")
    private let installTitle = ChromeLabel(labelWithString: "")
    private let installDetail = ChromeLabel(wrappingLabelWithString: "")
    private let installButton = HomeChiefOnboardingButton(style: .row, title: "")
    private let installSpinner = StatusIndicatorView.spinner()
    private let installCancel = HomeChiefOnboardingButton(style: .link, title: HomeChiefOnboardingStrings.cancel)
    private let signInNumber = Number(text: "2")
    private let signInTitle = ChromeLabel(labelWithString: "")
    private let ways = HomeChiefOnboardingSegments()
    private let signInDetail = ChromeLabel(wrappingLabelWithString: "")
    /// OpenCode's key page, in the default browser (Lucas 2026-12-09: pages from this card open there, always).
    private let getKey = HomeChiefOnboardingButton(style: .link, title: HomeChiefOnboardingStrings.getKey)
    nonisolated static let openCodeKeys = URL(string: "https://opencode.ai/auth")
    private let keyBox = NSView()
    private let keyField = NSSecureTextField()
    private let signInButton = HomeChiefOnboardingButton(style: .row, title: "")
    private let signInSpinner = StatusIndicatorView.spinner()
    private let signInCancel = HomeChiefOnboardingButton(style: .link, title: HomeChiefOnboardingStrings.cancel)

    private var harness = ""
    private var installed = false
    private var installFailed = false
    private var signInFailed = false
    /// The sign-in waits for the code its page shows; `codeWrong`, the last one did not work.
    private var entering = false
    private var codeWrong = false
    private var way: String?
    struct FramesKey: Equatable {
        let width: CGFloat; let scale: CGFloat; let stateGeneration: Int; let backingScale: CGFloat
    }
    private var scale: CGFloat = 1
    private var appliedScale: CGFloat?
    private var ink: HomeChiefOnboardingInk?
    private var stateGeneration = 0
    private(set) var cachedFrames: (key: FramesKey, height: CGFloat, split: CGFloat, place: [(NSView, CGRect)])?

    static let rowPad: CGFloat = 10
    static let numberSide: CGFloat = 20
    static let numberGap: CGFloat = 10
    static let lineGap: CGFloat = 6
    static let fieldHeight: CGFloat = 24
    static let fieldRadius: CGFloat = 6

    override init(frame: NSRect) {
        super.init(frame: frame)
        for label in [installTitle, installDetail, signInTitle, signInDetail] { label.isSelectable = false }
        installDetail.maximumNumberOfLines = 3
        signInDetail.maximumNumberOfLines = 3
        keyBox.wantsLayer = true
        keyField.isBordered = false
        keyField.drawsBackground = false
        keyField.focusRingType = .none
        keyField.placeholderString = HomeChiefOnboardingStrings.keyPlaceholder
        keyField.setAccessibilityLabel(HomeChiefOnboardingStrings.keyPlaceholder)
        keyField.target = self
        keyField.action = #selector(submitField)
        installButton.onClick = { [weak self] in self.map { $0.onAction(.install($0.harness)) } }
        installCancel.onClick = { [weak self] in self?.onAction(.cancelSetup) }
        signInCancel.onClick = { [weak self] in self?.onAction(.cancelSetup) }
        signInButton.onClick = { [weak self] in self?.signIn() }
        getKey.onClick = { if let page = Self.openCodeKeys { NSWorkspace.shared.openInBackground(page) } }
        ways.onPick = { [weak self] value in self.map { $0.onAction(.way($0.harness, value)) } }
        for view in [installNumber, installTitle, installDetail, installButton, installSpinner, installCancel, signInNumber, signInTitle,
                     ways, signInDetail, getKey, keyBox, keyField, signInButton, signInSpinner, signInCancel] as [NSView] { addSubview(view) }
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Shows harness `id` (titled `title`) in `setup`, with `activity` when it is this harness's.
    func show(harness id: String, title: String, setup: HomeChiefOnboardingEngine.Setup, way: String?,
              activity: HomeChiefOnboardingEngine.Activity?) {
        if id != harness { keyField.stringValue = "" }
        harness = id
        self.way = way
        let product = HomeChiefOnboardingStrings.product(id)
        let mine = activity?.harness == id ? activity : nil
        installed = setup.state != .notInstalled
        var installing = false, signingIn = false, code: String?, failure: String?
        let wasEntering = entering
        entering = false
        codeWrong = false
        switch mine {
        case .installing: installing = true
        case .signingIn(_, let shown): signingIn = true; code = shown
        case .failed(_, let message): failure = message
        case .enteringCode(_, let wrong): entering = true; codeWrong = wrong
        case nil: break
        }
        if entering != wasEntering { keyField.stringValue = "" }
        installFailed = failure != nil && !installed
        signInFailed = failure != nil && installed

        installNumber.done = installed
        installTitle.stringValue = installed ? HomeChiefOnboardingStrings.installedTitle(product)
            : installing ? HomeChiefOnboardingStrings.installingTitle(product) : HomeChiefOnboardingStrings.installTitle(product)
        installDetail.stringValue = installFailed ? failure ?? "" : installed ? "" : HomeChiefOnboardingStrings.installDetail
        installDetail.isHidden = installDetail.stringValue.isEmpty
        installButton.title = installFailed ? HomeChiefOnboardingStrings.tryAgain : HomeChiefOnboardingStrings.install
        installButton.isHidden = installed || installing
        installCancel.isHidden = !installing
        installSpinner.spin(installing)

        signInTitle.stringValue = HomeChiefOnboardingStrings.signInTitle(title)
        let options = setup.ways
        ways.setItems(options.map { (value: $0, title: HomeChiefOnboardingStrings.wayTitle($0)) })
        ways.selected = way
        ways.isEnabled = !signingIn && !entering
        ways.isHidden = !installed || options.count < 2
        let current = way ?? "browser"
        signInDetail.stringValue = !installed ? HomeChiefOnboardingStrings.signInNext
            : signingIn ? HomeChiefOnboardingStrings.waitHelp(code: code)
            : entering ? HomeChiefOnboardingStrings.codeHelp(wrong: codeWrong)
            : signInFailed ? (failure?.isEmpty == false ? failure ?? "" : HomeChiefOnboardingStrings.signInFailed)
            : HomeChiefOnboardingStrings.wayHelp(current, harness: id)
        let takesText = installed && (current == "key" || entering)
        keyBox.isHidden = !takesText
        // A key or code leaves the field once it is no longer asked for.
        if !takesText { keyField.stringValue = "" }
        getKey.isHidden = !takesText || entering || id != HomeChiefOnboardingEngine.opencode
        keyField.isHidden = !takesText
        let placeholder = entering ? HomeChiefOnboardingStrings.codePlaceholder : HomeChiefOnboardingStrings.keyPlaceholder
        keyField.placeholderString = placeholder
        keyField.setAccessibilityLabel(placeholder)
        signInButton.title = entering ? HomeChiefOnboardingStrings.stateSignIn
            : signInFailed && current != "key" ? HomeChiefOnboardingStrings.tryAgain
            : HomeChiefOnboardingStrings.signInButton(current, harness: id)
        signInButton.isHidden = !installed || signingIn
        signInCancel.isHidden = !signingIn && !entering
        signInSpinner.spin(signingIn)
        for view in [signInNumber, signInTitle, signInDetail] as [NSView] { view.alphaValue = installed ? 1 : 0.5 }
        stateGeneration += 1
        cachedFrames = nil
        if let ink { applyInk(ink) }
        needsLayout = true
    }

    private func signIn() {
        if entering || way == "key" { submitField() } else { onAction(.signIn(harness)) }
    }

    /// The field's key or code, sent once it is not empty.
    @objc private func submitField() {
        let text = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onAction(entering ? .submitCode(harness, text) : .saveKey(harness, text))
    }

    func applyScale(_ scale: CGFloat) {
        guard appliedScale != scale else { return }
        appliedScale = scale
        self.scale = scale
        cachedFrames = nil
        let titleFont = NSFont.systemFont(ofSize: TypeScale.Base.body * scale, weight: TypeScale.emphasis)
        let detailFont = NSFont.systemFont(ofSize: TypeScale.Base.caption * scale)
        for label in [installTitle, signInTitle] { label.font = titleFont }
        for label in [installDetail, signInDetail] { label.font = detailFont }
        keyField.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        keyBox.layer?.cornerRadius = Self.fieldRadius * scale
        for number in [installNumber, signInNumber] { number.applyScale(scale) }
        for button in [installButton, installCancel, signInButton, signInCancel, getKey] { button.applyScale(scale) }
        ways.applyScale(scale)
        needsLayout = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedFrames = nil
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        for label in [installTitle, signInTitle] { label.textColor = ink.text }
        installDetail.textColor = installFailed ? ink.warnIcon : ink.secondary
        signInDetail.textColor = signInFailed || codeWrong ? ink.warnIcon : ink.secondary
        for number in [installNumber, signInNumber] { number.applyInk(ink) }
        let filled = HomeChiefOnboardingButton.Ink(text: ink.card, hoverText: ink.card, fill: ink.text,
                                                   hoverFill: ink.text.withAlphaComponent(0.88), pressedFill: ink.text.withAlphaComponent(0.78))
        for button in [installButton, signInButton] { button.applyInk(filled) }
        for button in [installCancel, signInCancel] { button.applyInk(.init(text: ink.secondary, hoverText: ink.text, hoverFill: ink.hover)) }
        getKey.applyInk(.init(text: ink.blue, hoverText: ink.blue, hoverFill: ink.hover))
        ways.applyInk(ink, hover: ink.hover)
        keyBox.layer?.backgroundColor = ink.field.cgColor
        keyBox.layer?.borderColor = ink.fieldBorder.cgColor
        keyBox.layer?.borderWidth = 1 / max(1, window?.backingScaleFactor ?? 2)
        keyField.textColor = ink.text
    }

    // MARK: Layout

    /// The view's height when `width` wide.
    func height(for width: CGFloat) -> CGFloat { frames(width: width).height }

    /// The y of the hairline between the two rows when `width` wide, from the view's top.
    func split(for width: CGFloat) -> CGFloat { frames(width: width).split }

    override func layout() {
        super.layout()
        for (view, frame) in frames(width: bounds.width).place where view.frame != frame { view.frame = frame }
    }

    private func frames(width: CGFloat) -> (height: CGFloat, split: CGFloat, place: [(NSView, CGRect)]) {
        let key = FramesKey(width: width, scale: scale, stateGeneration: stateGeneration, backingScale: window?.backingScaleFactor ?? 2)
        if let cached = cachedFrames, cached.key == key { return (cached.height, cached.split, cached.place) }
        let s = scale, inset = 2 * s, side = Self.numberSide * s, copyX = side + Self.numberGap * s
        var place: [(NSView, CGRect)] = []
        func text(_ label: ChromeLabel, x: CGFloat, y: CGFloat, width: CGFloat) -> CGFloat {
            let height = ceil(label.size(forWidth: width + 2 * inset).height)
            place.append((label, CGRect(x: x - inset, y: y, width: width + 2 * inset, height: height)))
            return height
        }
        func trailing(_ button: HomeChiefOnboardingButton, spinner: StatusIndicatorView, cancel: HomeChiefOnboardingButton,
                      centerY: CGFloat) -> CGFloat {
            if !button.isHidden {
                let w = button.fittingWidth
                place.append((button, CGRect(x: width - w, y: centerY - button.height / 2, width: w, height: button.height)))
                return w
            }
            guard !cancel.isHidden else { return 0 }
            let w = cancel.fittingWidth, spin = 16 * s
            place.append((cancel, CGRect(x: width - w, y: centerY - cancel.height / 2, width: w, height: cancel.height)))
            place.append((spinner, CGRect(x: width - w - 6 * s - spin, y: centerY - spin / 2, width: spin, height: spin)))
            return w + 6 * s + spin
        }

        // Row 1: install.
        var y = Self.rowPad * s
        let top1 = y
        let titleHeight = ceil(installTitle.intrinsicContentSize.height)
        let action1 = trailing(installButton, spinner: installSpinner, cancel: installCancel, centerY: top1 + max(side, titleHeight) / 2)
        let copy1 = max(0, width - copyX - (action1 > 0 ? action1 + 10 * s : 0))
        y += text(installTitle, x: copyX, y: y, width: copy1)
        if !installDetail.isHidden { y += 1 * s; y += text(installDetail, x: copyX, y: y, width: copy1) }
        let rowHeight1 = max(y - top1, side)
        place.append((installNumber, CGRect(x: 0, y: top1 + (installDetail.isHidden ? (rowHeight1 - side) / 2 : 0), width: side, height: side)))
        y = top1 + rowHeight1 + Self.rowPad * s
        let split = y

        // Row 2: sign in.
        y += Self.rowPad * s
        let top2 = y
        place.append((signInNumber, CGRect(x: 0, y: top2 - 1 * s, width: side, height: side)))
        let copy2 = max(0, width - copyX)
        y += text(signInTitle, x: copyX, y: y, width: copy2)
        if !ways.isHidden {
            y += Self.lineGap * s
            place.append((ways, CGRect(x: copyX, y: y, width: ways.fittingWidth, height: ways.height)))
            y += ways.height
        }
        y += Self.lineGap * s
        y += text(signInDetail, x: copyX, y: y, width: copy2)
        if !getKey.isHidden {
            // The link's text lines up with the copy: its 6 point padding sits left of it.
            y += 2 * s
            place.append((getKey, CGRect(x: copyX - 6 * s, y: y, width: getKey.fittingWidth, height: getKey.height)))
            y += getKey.height
        }
        if !keyBox.isHidden {
            y += Self.lineGap * s
            let buttonWidth = signInButton.isHidden ? 0 : signInButton.fittingWidth + 6 * s
            // A key being saved: the spinner sits before Cancel, in the button's place.
            let saving = signInButton.isHidden && !signInCancel.isHidden, spin = 16 * s
            let cancelWidth = signInCancel.isHidden ? 0 : signInCancel.fittingWidth + 4 * s + (saving ? spin + 6 * s : 0)
            let box = CGRect(x: copyX, y: y, width: max(0, copy2 - buttonWidth - cancelWidth), height: Self.fieldHeight * s)
            place.append((keyBox, box))
            let fieldHeight = ceil(keyField.intrinsicContentSize.height)
            place.append((keyField, CGRect(x: box.minX + 8 * s, y: box.midY - fieldHeight / 2, width: max(0, box.width - 16 * s), height: fieldHeight)))
            if !signInButton.isHidden {
                place.append((signInButton, CGRect(x: box.maxX + 6 * s, y: box.midY - signInButton.height / 2,
                                                   width: signInButton.fittingWidth, height: signInButton.height)))
            }
            if !signInCancel.isHidden {
                let cancelX = copyX + copy2 - signInCancel.fittingWidth
                place.append((signInCancel, CGRect(x: cancelX, y: box.midY - signInCancel.height / 2,
                                                   width: signInCancel.fittingWidth, height: signInCancel.height)))
                if saving { place.append((signInSpinner, CGRect(x: cancelX - 6 * s - spin, y: box.midY - spin / 2, width: spin, height: spin))) }
            }
            y += box.height
        } else if !signInButton.isHidden || !signInCancel.isHidden {
            y += Self.lineGap * s
            if !signInButton.isHidden {
                place.append((signInButton, CGRect(x: copyX, y: y, width: signInButton.fittingWidth, height: signInButton.height)))
                y += signInButton.height
            } else {
                let spin = 16 * s, h = signInCancel.height
                place.append((signInSpinner, CGRect(x: copyX, y: y + (h - spin) / 2, width: spin, height: spin)))
                place.append((signInCancel, CGRect(x: copyX + spin + 6 * s, y: y, width: signInCancel.fittingWidth, height: h)))
                y += h
            }
        }
        y += Self.rowPad * s
        let totalHeight = ceil(y)
        cachedFrames = (key, totalHeight, split, place)
        return (totalHeight, split, place)
    }

    /// A row's number in its circle, or a check once its step is done.
    private final class Number: NSView {
        private let label = ChromeLabel(labelWithString: "")
        private static let checkImage: NSImage? = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        private let check = NSImageView()
        private var scale: CGFloat = 1
        private var ink: HomeChiefOnboardingInk?
        var done = false { didSet { if done != oldValue { update() } } }

        init(text: String) {
            super.init(frame: .zero)
            wantsLayer = true
            label.stringValue = text
            label.alignment = .center
            label.isSelectable = false
            check.image = Self.checkImage
            addSubview(label)
            addSubview(check)
            setAccessibilityElement(false)
            update()
        }

        required init?(coder: NSCoder) { nil }

        nonisolated override var isFlipped: Bool { true }

        func applyScale(_ scale: CGFloat) {
            self.scale = scale
            label.font = .systemFont(ofSize: TypeScale.Base.caption * scale, weight: TypeScale.emphasis)
            check.symbolConfiguration = .init(pointSize: 9 * scale, weight: TypeScale.strong)
            needsLayout = true
        }

        func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
            self.ink = ink
            update()
        }

        private func update() {
            label.isHidden = done
            check.isHidden = !done
            guard let ink else { return }
            layer?.backgroundColor = (done ? ink.switchOn.withAlphaComponent(0.16) : ink.insetStrong).cgColor
            label.textColor = ink.secondary
            check.contentTintColor = ink.switchOn
        }

        override func layout() {
            super.layout()
            let radius = bounds.height / 2
            if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
            if !label.isHidden {
                let height = ceil(label.intrinsicContentSize.height)
                let labelFrame = CGRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
                if label.frame != labelFrame { label.frame = labelFrame }
            }
            let checkFrame = bounds.insetBy(dx: 4 * scale, dy: 4 * scale)
            if check.frame != checkFrame { check.frame = checkFrame }
        }
    }
}
