#if os(iOS)
import SwiftUI
import UIKit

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
        CodeFieldView(characters: characters, length: length)
    }

    func updateUIView(_ view: CodeFieldView, context: Context) {
        let text = $text, isFocused = $isFocused
        view.configure(characters: characters, length: length, contentType: contentType)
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
    private(set) var characters: CodeEntryCharacters
    private(set) var length: Int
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

    /// What the boxes take, from SwiftUI on each update: a caller that changes
    /// the layout or the characters gets the new length and keyboard.
    func configure(characters: CodeEntryCharacters, length: Int, contentType: UITextContentType?) {
        if field.textContentType != contentType { field.textContentType = contentType }
        guard characters != self.characters || length != self.length else { return }
        self.characters = characters
        self.length = length
        field.keyboardType = characters.keyboard
        if field.isFirstResponder { field.reloadInputViews() }
    }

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
    /// Text an input method is still composing stays until it commits.
    func show(_ code: String) {
        self.code = code
        if field.markedTextRange == nil, field.text != code { field.text = code }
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

    /// A key. While an input method composes (marked text) the field is left
    /// alone; its commit sends one more edit.
    @objc private func edited() {
        guard field.markedTextRange == nil else { return }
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
    /// paste over what it replaces: a whole code replaces the characters typed
    /// before it, and dictation revising its own words replaces them.
    func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        guard isEnabled else { return false }
        guard string.count > 1, textField.markedTextRange == nil else { return true }
        let text = (textField.text ?? "") as NSString
        let replaced = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        let kept = characters.normalized(text.replacingCharacters(in: replaced, with: ""), length: length)
        change(to: characters.pasted(string, into: kept, length: length))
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
        // VoiceOver's element for the code: the boxes drawn over it are hidden from it.
        isAccessibilityElement = true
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

/// PREVIEW ONLY: glass variants of the Paste button, compared in the DEBUG lab.
struct PasteGlassVariant: ViewModifier {
    let variant: Int
    let fill: Color
    func body(content: Content) -> some View {
        switch variant {
        case 1: AnyView(content.buttonStyle(.glass).tint(theme.colors.label.color))
        case 2: AnyView(content.buttonStyle(.glassProminent).tint(fill))
        case 3: AnyView(content.buttonStyle(.glass).tint(fill))
        case 4: AnyView(content.tint(fill).glassEffect(.regular.interactive(), in: .capsule))
        default: AnyView(content.buttonStyle(.glass))
        }
    }
}

/// The system Paste button for code boxes (SwiftUI `PasteButton`), shown
/// under them while they are empty. iOS draws it and grants the paste on its
/// tap, so it shows no "Allow Paste" prompt and the pasteboard is read only
/// then; VoiceOver reads it as "Paste, button". It fades out once a character
/// is in, keeping its place so nothing under it moves.
public struct CodePasteButton: View {
    @Binding var text: String
    let characters: CodeEntryCharacters
    let length: Int
    let variant: Int
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    /// - Parameters:
    ///   - text: The code ``CodeBoxes`` shows.
    ///   - groups: The boxes' groups (their total is the code's length).
    ///   - characters: The accepted characters.
    public init(text: Binding<String>, groups: [Int] = [6], characters: CodeEntryCharacters, variant: Int = 0) {
        _text = text
        self.characters = characters
        length = groups.reduce(0, +)
        self.variant = variant
    }

    private var isShown: Bool { text.isEmpty && isEnabled }

    /// iOS draws the button's title and icon white whatever the style asks, and
    /// darkens a fill that white does not read on (the boxes' light
    /// `surfaceRaised` came out a gray that looked disabled). So: the primary
    /// button's fill in light, the boxes' fill in dark.
    private var fill: Color {
        colorScheme == .dark ? theme.colors.surfaceRaised.color : theme.colors.neutralAccent.color
    }

    public var body: some View {
        let code = $text, characters = characters, length = length
        PasteButton(payloadType: String.self) { @Sendable strings in
            guard let pasted = strings.first(where: { !$0.isEmpty }) else { return }
            Task { @MainActor in
                code.wrappedValue = characters.pasted(pasted, into: code.wrappedValue, length: length)
            }
        }
        .modifier(PasteGlassVariant(variant: variant, fill: fill))
        .buttonBorderShape(.capsule)
        .labelStyle(.titleAndIcon)
        .accessibilityIdentifier("codeBoxes.paste")
        .opacity(isShown ? 1 : 0)
        .allowsHitTesting(isShown)
        .accessibilityHidden(!isShown)
        .animation(theme.motion.snap.animation.unlessReduceMotion, value: isShown)
    }
}
#endif
