#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private let theme = CmuxMobileTheme.standard

/// The input of ``CodeBoxes``: a `UITextField` laid over the boxes, drawn
/// invisibly, that takes the keyboard, `.oneTimeCode` autofill and paste.
///
/// Aziz, 2026-12-05: "we should enable pasting in the email code in login for
/// ios". The boxes were drawn over a 1 x 1 SwiftUI `TextField`, so a hold on them
/// had nothing to show the edit menu for. Now a hold on the boxes shows the
/// system edit menu with Paste, pointing at them; Command-V and VoiceOver's
/// Edit rotor reach the same `paste(_:)`. Every paste goes through
/// ``CodeEntryCharacters/pasted(_:into:length:)``. The pasteboard is read only
/// when the person picks Paste, never on appear, so iOS shows no paste prompt.
struct CodeField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let characters: CodeEntryCharacters
    let length: Int
    let contentType: UITextContentType?

    func makeUIView(context: Context) -> CodeFieldView {
        let view = CodeFieldView(characters: characters, length: length)
        view.field.textContentType = contentType
        return view
    }

    func updateUIView(_ view: CodeFieldView, context: Context) {
        let text = $text, isFocused = $isFocused
        view.onChange = { code in text.wrappedValue = code }
        view.onFocus = { focused in if isFocused.wrappedValue != focused { isFocused.wrappedValue = focused } }
        view.isEnabled = context.environment.isEnabled
        view.show(text.wrappedValue)
    }
}

/// UIKit host of the code's field: it takes every touch on the boxes (a tap
/// focuses the field, a hold shows the edit menu), so the field's own text
/// gestures never move its caret off the end.
@MainActor
final class CodeFieldView: UIView {
    let field = CodeTextField()
    let characters: CodeEntryCharacters
    let length: Int
    /// The normalized code the field holds and the boxes show.
    private(set) var code = ""
    /// Called with the new code after a key, an autofill or a paste.
    var onChange: ((String) -> Void)?
    var onFocus: ((Bool) -> Void)?
    /// Off while the code verifies: no typing, no paste, no menu.
    var isEnabled = true {
        didSet { field.acceptsInput = isEnabled }
    }

    private lazy var menu = UIEditMenuInteraction(delegate: self)

    init(characters: CodeEntryCharacters, length: Int) {
        self.characters = characters
        self.length = length
        super.init(frame: .zero)
        backgroundColor = .clear
        field.keyboardType = characters.keyboard
        field.onPaste = { [weak self] pasted in self?.insertPasted(pasted) }
        field.frame = bounds
        field.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        field.delegate = self
        field.addTarget(self, action: #selector(edited), for: .editingChanged)
        field.addInteraction(menu)
        addSubview(field)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        addGestureRecognizer(hold)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Every touch inside is this view's: the field under it draws nothing and
    /// keeps its caret at the end.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, self.point(inside: point, with: event) else { return nil }
        return self
    }

    /// The field takes focus each time the boxes appear (the code step opens
    /// with the keyboard up).
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, self.isEnabled, !self.field.isFirstResponder else { return }
            self.field.becomeFirstResponder()
        }
    }

    /// Shows `code` (normalized, from the binding) in the field, caret at the end.
    func show(_ code: String) {
        self.code = code
        if field.text != code { field.text = code }
    }

    /// A paste: a whole pasted code replaces the boxes, a part goes after them.
    func insertPasted(_ pasted: String) {
        change(to: characters.pasted(pasted, into: code, length: length))
    }

    /// The field shows the normalized code at once (a seventh key on a full
    /// code leaves the binding as it was, so SwiftUI draws no update). A key
    /// or a paste puts the edit menu away.
    private func change(to newCode: String) {
        menu.dismissMenu()
        show(newCode)
        onChange?(newCode)
    }

    /// Whether the field's Paste would paste now (text on the pasteboard,
    /// not verifying). It reads nothing from the pasteboard.
    var canPaste: Bool {
        field.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil)
    }

    /// Shows the edit menu at `point` (in `field`), when the field can paste.
    func showMenu(at point: CGPoint) {
        guard canPaste else { return }
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: point))
    }

    @objc private func edited() {
        change(to: characters.normalized(field.text ?? "", length: length))
    }

    /// A tap brings the keyboard back (the menu is the hold's, so a tap to
    /// type never covers the boxes with it).
    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard isEnabled, !field.isFirstResponder else { return }
        field.becomeFirstResponder()
    }

    @objc private func held(_ hold: UILongPressGestureRecognizer) {
        guard hold.state == .began, isEnabled else { return }
        if !field.isFirstResponder { field.becomeFirstResponder() }
        showMenu(at: hold.location(in: field))
    }
}

extension CodeFieldView: @MainActor UITextFieldDelegate {
    func textFieldDidBeginEditing(_ textField: UITextField) {
        onFocus?(true)
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        menu.dismissMenu()
        onFocus?(false)
    }

    /// A key goes in as typed. Text that arrives at once (the keyboard's
    /// `.oneTimeCode` suggestion from Mail or Messages, dictation) goes in as a
    /// paste, so a whole code replaces the characters typed before it.
    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        guard isEnabled else { return false }
        guard string.count > 1, textField.markedTextRange == nil else { return true }
        insertPasted(string)
        return false
    }

    /// The caret stays at the end (a hardware keyboard's arrows move it), so a
    /// typed character always goes in the next box.
    func textFieldDidChangeSelection(_ textField: UITextField) {
        guard textField.markedTextRange == nil else { return }
        let end = textField.endOfDocument
        guard let range = textField.selectedTextRange,
              !range.isEmpty || textField.offset(from: range.start, to: end) != 0 else { return }
        textField.selectedTextRange = textField.textRange(from: end, to: end)
    }
}

extension CodeFieldView: @MainActor UIEditMenuInteractionDelegate {
    /// The system's suggestions: the field allows only Paste (``CodeTextField``).
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        UIMenu(children: suggestedActions)
    }

    /// The menu points at the boxes where they were touched, from above.
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        let x = min(max(configuration.sourcePoint.x, 0), field.bounds.width)
        return CGRect(x: x - 1, y: 0, width: 2, height: field.bounds.height)
    }
}

/// The text field under the boxes: invisible (clear text and caret), with
/// Paste as its only edit action. Its accessibility value is the code the
/// boxes show.
@MainActor
final class CodeTextField: UITextField {
    /// The pasteboard Paste reads (tests pass their own).
    var pasteboard: UIPasteboard = .general
    /// Called with the pasteboard's text when the person picks Paste.
    var onPaste: ((String) -> Void)?
    /// Off while the code verifies.
    var acceptsInput = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        textColor = .clear
        tintColor = .clear
        backgroundColor = .clear
        borderStyle = .none
        autocapitalizationType = .allCharacters
        autocorrectionType = .no
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        writingToolsBehavior = .none
        accessibilityLabel = String(localized: "codeBoxes.label", defaultValue: "Code", bundle: .module)
        accessibilityIdentifier = "codeBoxes.field"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Paste only, and only with text to paste. Checking for text does not
    /// read the pasteboard, so iOS asks nothing.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard action == #selector(paste(_:)) else { return false }
        return acceptsInput && pasteboard.hasStrings
    }

    override func paste(_ sender: Any?) {
        guard acceptsInput, let pasted = pasteboard.string, !pasted.isEmpty else { return }
        onPaste?(pasted)
    }

    /// No drawn caret or selection: the boxes draw the code and the focus ring.
    override func caretRect(for position: UITextPosition) -> CGRect { .zero }

    override func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }

    override func closestPosition(to point: CGPoint) -> UITextPosition? { endOfDocument }
}

/// The system Paste button for code boxes, shown under them while they are
/// empty. iOS draws it (`UIPasteControl`) and grants the paste on its tap, so
/// it shows no "Allow Paste" prompt and the pasteboard is read only then;
/// VoiceOver reads it as "Paste, button". It fades out once a character is in,
/// keeping its place so nothing under it moves.
public struct CodePasteButton: View {
    @Binding var text: String
    let characters: CodeEntryCharacters
    let length: Int
    @Environment(\.isEnabled) private var isEnabled

    /// - Parameters:
    ///   - text: The code ``CodeBoxes`` shows.
    ///   - groups: The boxes' groups (their total is the code's length).
    ///   - characters: The accepted characters.
    public init(text: Binding<String>, groups: [Int] = [6], characters: CodeEntryCharacters) {
        _text = text
        self.characters = characters
        length = groups.reduce(0, +)
    }

    private var isShown: Bool { text.isEmpty && isEnabled }

    public var body: some View {
        let code = $text, characters = characters, length = length
        CodePasteControl(isShown: isShown) { pasted in
            code.wrappedValue = characters.pasted(pasted, into: code.wrappedValue, length: length)
        }
        .fixedSize()
        .opacity(isShown ? 1 : 0)
        .allowsHitTesting(isShown)
        .accessibilityHidden(!isShown)
        .animation(theme.motion.snap.animation.unlessReduceMotion, value: isShown)
    }
}

/// `UIPasteControl` in the boxes' colors: the `surfaceRaised` fill and `label`
/// text. SwiftUI's `PasteButton` takes only a tint and draws white text on it,
/// so on the light fill iOS darkened it to a gray that looked disabled.
struct CodePasteControl: UIViewRepresentable {
    let isShown: Bool
    let onPaste: @MainActor (String) -> Void

    func makeUIView(context: Context) -> CodePasteControlView { CodePasteControlView() }

    func updateUIView(_ view: CodePasteControlView, context: Context) {
        view.onPaste = onPaste
        view.isUserInteractionEnabled = isShown
        view.accessibilityElementsHidden = !isShown
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: CodePasteControlView, context: Context) -> CGSize? {
        uiView.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
    }
}

/// Hosts the paste control and takes its paste: plain text only, handed to
/// ``onPaste`` on the main actor.
@MainActor
final class CodePasteControlView: UIView {
    var onPaste: (@MainActor (String) -> Void)?
    let control: UIPasteControl

    init() {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconAndLabel
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = theme.colors.surfaceRaised.uiColor
        configuration.baseForegroundColor = theme.colors.label.uiColor
        control = UIPasteControl(configuration: configuration)
        super.init(frame: .zero)
        pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.plainText.identifier, UTType.utf8PlainText.identifier])
        control.target = self
        control.accessibilityIdentifier = "codeBoxes.paste"
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentHuggingPriority(.required, for: .vertical)
        addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: leadingAnchor),
            control.trailingAnchor.constraint(equalTo: trailingAnchor),
            control.topAnchor.constraint(equalTo: topAnchor),
            control.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func paste(itemProviders: [NSItemProvider]) {
        for provider in itemProviders where provider.canLoadObject(ofClass: NSString.self) {
            _ = provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                guard let text = object as? String, !text.isEmpty else { return }
                DispatchQueue.main.async { self?.onPaste?(text) }
            }
            return
        }
    }

    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        itemProviders.contains { $0.canLoadObject(ofClass: NSString.self) }
    }
}
#endif
