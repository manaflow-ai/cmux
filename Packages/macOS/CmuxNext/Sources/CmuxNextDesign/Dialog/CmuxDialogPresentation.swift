public import AppKit
public import CmuxNextDesignTokens

/// One shown dialog, as its host and its drawing see it: the spec, every field's current value, and
/// the keyboard (`CmuxDialogKeys`). It draws nothing. The drawing is ``CmuxDialogView`` (a
/// ``CmuxDialogRendering``): the card sends the person's edits and presses here, and gets the values
/// automation sets and the focus moves keys ask.
/// `CmuxDialogCenter` owns the answer.
@MainActor
public final class CmuxDialogPresentation {
    public let id: Int
    public let spec: CmuxDialogSpec
    /// The window's active-look scope the card keeps the key look with while it fades out.
    public let activeLook: ActiveLookScope?
    /// Every field's current value by field id.
    public private(set) var values: [String: CmuxDialogValue]
    /// Called once per press with the button id; the center ends the dialog.
    var onPress: ((String) -> Void)?
    /// The drawing of this dialog, while one shows it.
    public weak var renderer: (any CmuxDialogRendering)?
    /// The view the host shows (the card's region), while it is on screen.
    public internal(set) weak var view: NSView?
    /// The card's rect in ``view``'s coordinates, as it last laid out; nil before.
    public var cardRect: CGRect? {
        didSet {
            guard cardRect != nil else { return }
            resumeCardWaiters()
            onCardRect?()
        }
    }
    /// The host follows the card (an app-scope dialog's region grows to hold it).
    var onCardRect: (() -> Void)?
    /// Who waits for the card's first rect (`debug.dialog_strip`): resumed when it arrives.
    var cardWaiters: [CheckedContinuation<Void, Never>] = []

    func resumeCardWaiters() {
        let waiters = cardWaiters
        cardWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    init(id: Int, spec: CmuxDialogSpec, activeLook: ActiveLookScope?) {
        self.id = id
        self.spec = spec
        self.activeLook = activeLook
        values = Self.initialValues(spec)
    }

    /// The card floats over other apps (``CmuxFloatingDialogPanel``), not over a cmux window: it draws the transient
    /// glass, whose veil is the theme's glass tint, whatever its spec asks. The sheet glass's gray veil is dropped by
    /// the shipped Liquid Glass variant, so over another app it drew bare, untinted glass in every theme (Leo,
    /// 2026-11-22: "im not sure what was up with the glass on it, and the lack of theming on it too").
    public private(set) var floatsOverApps = false

    /// A dialog shown outside ``CmuxDialogCenter``, by a host of its own (``CmuxFloatingDialogPanel``: a
    /// prompt over every app). `onPress` gets each press with the button's id, by click or key. `floatsOverApps`:
    /// see ``floatsOverApps``.
    public static func standalone(_ spec: CmuxDialogSpec, activeLook: ActiveLookScope? = nil, floatsOverApps: Bool = false,
                                  onPress: @escaping (String) -> Void) -> CmuxDialogPresentation {
        let dialog = CmuxDialogPresentation(id: 0, spec: spec, activeLook: activeLook)
        dialog.floatsOverApps = floatsOverApps
        dialog.onPress = onPress
        return dialog
    }

    /// Whether the card draws the transient (theme-tinted) glass: its spec asks for it, or it floats over other apps.
    /// Neutral sheet dialogs (`usesNeutralSheetStyle`) opt out of the theme tint and draw the neutral sheet surface.
    public var usesTransientMaterial: Bool { !spec.usesNeutralSheetStyle && (spec.usesTransientMaterial || floatsOverApps) }

    /// The window the dialog shows in (its overlay panel), while it shows.
    public var window: NSWindow? { view?.window }
    /// The host presented ``view`` in its overlay (it may wait in its source window before, while its
    /// card draws); false again when the overlay hides it.
    public private(set) var isPresented = false
    private var presentedWaiters: [() -> Void] = []

    /// Runs `body` once ``view`` is presented in its overlay, now when it is.
    public func whenPresented(_ body: @escaping () -> Void) {
        if isPresented { body() } else { presentedWaiters.append(body) }
    }

    func notePresented(_ presented: Bool) {
        isPresented = presented
        guard presented else { return }
        shownAt = max(shownAt, ProcessInfo.processInfo.systemUptime)
        let waiters = presentedWaiters
        presentedWaiters = []
        waiters.forEach { $0() }
    }

    // MARK: From the drawing

    /// The person changed fields: values for ids the spec has, of the kind the field takes. ``onEdit`` hears each
    /// change (a host that follows the fields: a pick that fills another field, Add enabled once the host parses).
    public func edited(_ edits: [String: CmuxDialogValue]) {
        let before = values
        for (id, value) in edits where accepts(value, for: id) { values[id] = value }
        if values != before { onEdit?(values) }
    }

    /// Told the fields' values after each change the person made.
    public var onEdit: (([String: CmuxDialogValue]) -> Void)?

    /// The person pressed button `id` with these field values; false when the dialog has no such button.
    @discardableResult
    public func press(_ id: String, values edits: [String: CmuxDialogValue] = [:]) -> Bool {
        guard spec.buttons.contains(where: { $0.id == id }) || spec.fields.contains(where: { $0.actionIDs.contains(id) }) else { return false }
        edited(edits)
        onPress?(id)
        return true
    }

    // MARK: Automation and missed keys

    /// Sets one field (automation); false when the dialog has no such field or the value does not fit it.
    @discardableResult
    public func setValue(_ value: CmuxDialogValue, for id: String) -> Bool {
        guard accepts(value, for: id) else { return false }
        values[id] = value
        renderer?.dialogValuesChanged(self)
        return true
    }

    /// When the dialog showed, in system uptime (`NSEvent.timestamp`'s clock): made, then presented in its overlay.
    public internal(set) var shownAt = ProcessInfo.processInfo.systemUptime

    /// Whether `event` is a Return the person typed before the dialog showed, or one held down since (a key repeat):
    /// type-ahead meant for the view under it (a close question comes up a daemon read after the press, while
    /// the person may type on in the terminal), so it never presses the default button (#74398). A Return typed
    /// once the dialog shows presses it. Only a timestamp up to ``typeAheadWindow`` before the dialog counts: a posted
    /// event can carry none (0) or one off the uptime clock (macOS 27 reads a CGEvent's mach ticks as nanoseconds,
    /// DebugKeySequence+Retime), and such a Return still presses.
    public func isTypedAheadReturn(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, Self.key(event) == .return else { return false }
        if event.isARepeat { return true }
        let age = shownAt - event.timestamp
        return event.timestamp > 0 && age > 0 && age < Self.typeAheadWindow
    }

    /// How long before the dialog showed a typed Return is still type-ahead (a close question's daemon read takes well under it).
    public static let typeAheadWindow: TimeInterval = 10

    /// Whether an event is the person's own hardware HID input (``CmuxDialogCenter/isPersonEvent``): gates
    /// keyboard Return on ``CmuxDialogButton/personOnly`` consent buttons so real hardware Enter confirms
    /// while posted/synthetic keys remain blocked.
    public var isPersonEvent: @MainActor (NSEvent) -> Bool = { _ in false }

    /// Runs the person's key-down `event` against this dialog (the card's keyboard, a key that missed it); true when
    /// the dialog used it. A typed-ahead Return (``isTypedAheadReturn(_:)``) is taken and presses nothing.
    @discardableResult
    public func handle(_ event: NSEvent) -> Bool {
        if isTypedAheadReturn(event) { return true }
        guard let key = Self.key(event) else { return false }
        let modifiers = Self.modifiers(event)
        if handle(key, modifiers: modifiers) { return true }
        if key == .return, modifiers.isDisjoint(with: [.option, .control]),
           let button = spec.personReturnButton, isPersonEvent(event),
           event.timestamp == 0 || event.timestamp >= shownAt + NSEvent.doubleClickInterval {
            press(button.id)
            return true
        }
        return false
    }

    /// Runs `key` against this dialog; true when the dialog used it.
    @discardableResult
    public func handle(_ key: CmuxDialogKeys.Key, modifiers: CmuxDialogKeys.Modifiers) -> Bool {
        if let action = CmuxDialogKeys.action(for: key, modifiers: modifiers, in: spec) {
            switch action {
            case .press(let id): press(id)
            case .focusNext: renderer?.dialogMoveFocus(self, backward: false)
            case .focusPrevious: renderer?.dialogMoveFocus(self, backward: true)
            }
            return true
        }
        if key == .return, modifiers.isDisjoint(with: [.option, .control]),
           let button = spec.returnButton {
            press(button.id)
            return true
        }
        return false
    }

    /// The key that presses `button`, as the card shows it (`dialog.shownHint`); nil when none does or the layout draws no
    /// key glyphs.
    public func hint(for button: CmuxDialogButton) -> CmuxDialogKeyHint? {
        if let hint = DialogWireButtonInSpec(button, spec).hint("dialog.shownHint") { return hint }
        guard spec.layout != .safeDefault else { return nil }
        if spec.returnButton?.id == button.id || spec.personReturnButton?.id == button.id { return .return }
        return nil
    }

    static func key(_ event: NSEvent) -> CmuxDialogKeys.Key? {
        switch event.keyCode {
        case 36, 76: return .return
        case 53: return .escape
        case 48: return .tab
        default: return event.charactersIgnoringModifiers?.first.map { .character($0) }
        }
    }

    static func modifiers(_ event: NSEvent) -> CmuxDialogKeys.Modifiers {
        var modifiers: CmuxDialogKeys.Modifiers = []
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        return modifiers
    }

    // MARK: Values

    private func accepts(_ value: CmuxDialogValue, for id: String) -> Bool {
        for field in spec.fields where field.id == id {
            switch (field, value) {
            case (.text, .text): return true
            case (.choice(_, _, let options, _), .text(let picked)): return options.contains { $0.value == picked && $0.isEnabled }
            case (.check, .bool): return true
            default: return false
            }
        }
        return false
    }

    /// The spec's initial values: a choice starts on its selected option when that one is enabled, else
    /// on the first enabled one (a disabled option is never the selection).
    static func initialValues(_ spec: CmuxDialogSpec) -> [String: CmuxDialogValue] {
        var values: [String: CmuxDialogValue] = [:]
        for field in spec.fields {
            switch field {
            case .text(let id, _, let initial, _, _): values[id] = .text(initial)
            case .choice(let id, _, let options, let selected):
                let enabled = options.filter(\.isEnabled)
                values[id] = .text(selected.flatMap { s in enabled.first { $0.value == s }?.value } ?? enabled.first?.value ?? "")
            case .check(let id, _, let on): values[id] = .bool(on)
            case .preview, .code, .copyLine, .pairingCode, .progress, .note, .steps: break
            }
        }
        return values
    }
}

/// What draws a shown dialog (``CmuxDialogView``): told when automation changes a value and when a
/// key moves the focus, so the card shows the same state the center reports.
@MainActor
public protocol CmuxDialogRendering: AnyObject {
    func dialogValuesChanged(_ dialog: CmuxDialogPresentation)
    func dialogMoveFocus(_ dialog: CmuxDialogPresentation, backward: Bool)
}
