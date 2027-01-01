import AppKit
import Carbon.HIToolbox

/// Turns AppKit events into `RemoteInputEvent`s for the sink. Containment:
/// nothing is sent unless `isActive` (control mode and the capture view is
/// first responder); deactivating sends ups for every held key and button,
/// so nothing stays pressed on the host.
@MainActor
final class RemoteInputController {
    enum KeyDecision: Equatable {
        /// Sent (or swallowed); the view stops here.
        case handled
        /// Not ours: let AppKit (menus, cmux shortcuts) have it.
        case local
        /// Pass through the input method; committed text arrives in `commitText`.
        case textInput
    }

    weak var sink: (any RemoteViewInputSink)?
    var settings = RemoteDesktopSettings()
    var releaseChord = RemoteReleaseChord.default
    /// The App's cmux shortcut matcher (KeyboardShortcutSettings).
    var isLocalShortcut: (NSEvent) -> Bool = { _ in false }
    var inputSourceIsASCIICapable: () -> Bool = RemoteInputController.currentInputSourceIsASCIICapable
    /// What a key code types on the viewer's current layout with these
    /// modifiers (nil when unknown), for `RemoteKeyboardPolicy.sendsAsText`.
    var layoutCharacters: (UInt16, NSEvent.ModifierFlags) -> String? = RemoteInputController.currentLayoutCharacters
    /// The view returns the keyboard to the viewer (resigns first responder).
    var onReleaseKeyboard: (() -> Void)?
    /// Events went to the sink: the person is using the desktop.
    var onInput: (() -> Void)?
    /// Control mode and first responder. Turning it off releases everything.
    var isActive = false {
        didSet { if oldValue, !isActive { releaseAll() } }
    }

    private(set) var keyboard = RemoteKeyboardState()
    private var scroll = RemoteScrollAccumulator()
    /// Keys the system shortcut tap took (`RemoteSystemShortcutTap`).
    private var systemShortcuts = RemoteSystemShortcuts()
    /// Keys whose down went to the input method: their ups are not sent.
    private var textRoutedKeys: Set<UInt16> = []

    func keyDown(_ event: NSEvent) -> KeyDecision {
        let route = RemoteKeyboardPolicy().route(
            keyCode: event.keyCode, modifiers: event.modifierFlags, mode: settings.keyboardMode,
            sendSystemShortcuts: settings.sendSystemShortcuts,
            inputSourceIsASCIICapable: inputSourceIsASCIICapable(), releaseChord: releaseChord,
            isLocalShortcut: !settings.sendSystemShortcuts && isLocalShortcut(event))
        switch route {
        case .releaseKeyboard:
            releaseAll()
            onReleaseKeyboard?()
            return .handled
        case .local:
            return .local
        case .physical:
            guard isActive else { return .local }
            let characters = event.characters
            // A key code with no HID usage types nothing on the host (it was dropped).
            let mapped = RemoteHIDKeyMap().usage(forKeyCode: event.keyCode) != nil
            if !(characters ?? "").isEmpty, RemoteKeyboardPolicy().sendsAsText(
                characters: characters,
                layoutCharacters: mapped ? layoutCharacters(event.keyCode, event.modifierFlags) : "",
                modifiers: event.modifierFlags) {
                // Its key code would type something else on the host: send the text,
                // and not the key's up.
                if !keyboard.heldKeys.contains(event.keyCode) { textRoutedKeys.insert(event.keyCode) }
                emit(RemoteInputEvent.textEvents(characters ?? ""))
                return .handled
            }
            emit(keyboard.keyDown(keyCode: event.keyCode, isRepeat: event.isARepeat))
            return .handled
        case .textInput:
            guard isActive else { return .local }
            textRoutedKeys.insert(event.keyCode)
            return .textInput
        }
    }

    func keyUp(_ event: NSEvent) {
        // An up the tap did not see (it was removed while the key was down).
        systemShortcuts.keyWentUp(event.keyCode)
        if textRoutedKeys.remove(event.keyCode) != nil { return }
        emit(keyboard.keyUp(keyCode: event.keyCode))
    }

    func flagsChanged(_ event: NSEvent) {
        guard isActive else { return }
        emit(keyboard.flagsChanged(keyCode: event.keyCode, flags: event.modifierFlags))
    }

    /// Text the input method committed (text mode, or auto with an IME).
    func commitText(_ text: String) {
        guard isActive, !text.isEmpty else { return }
        emit(RemoteInputEvent.textEvents(text))
    }

    /// The input method did not consume a key (e.g. Return while
    /// composing ended): send it as a physical key after all.
    func sendPhysical(for event: NSEvent) {
        guard isActive else { return }
        textRoutedKeys.remove(event.keyCode)
        emit(keyboard.keyDown(keyCode: event.keyCode, isRepeat: event.isARepeat))
    }

    func pointer(_ pixel: (x: Int32, y: Int32)) {
        guard isActive else { return }
        emit([.pointer(x: pixel.x, y: pixel.y)])
    }

    func button(_ button: RemoteMouseButton, down: Bool, at pixel: (x: Int32, y: Int32)) {
        if down {
            guard isActive else { return }
            emit([.pointer(x: pixel.x, y: pixel.y)] + keyboard.buttonDown(button))
        } else {
            emit(keyboard.buttonUp(button))
        }
    }

    func scroll(_ event: NSEvent) {
        scroll(deltaX: Double(event.scrollingDeltaX), deltaY: Double(event.scrollingDeltaY),
               precise: event.hasPreciseScrollingDeltas, phase: event.phase, momentumPhase: event.momentumPhase)
    }

    func scroll(deltaX: Double, deltaY: Double, precise: Bool,
                phase: NSEvent.Phase, momentumPhase: NSEvent.Phase) {
        guard isActive else { return }
        // Phased: the transport sends a plain `.scroll` to a host without `input.scroll_phase`.
        if let scrollEvent = scroll.addPhased(
            deltaX: deltaX, deltaY: deltaY, precise: precise,
            phase: phase, momentumPhase: momentumPhase) {
            emit([scrollEvent])
        }
    }

    /// A key the system shortcut tap saw before macOS: sends it and returns
    /// true when the tap takes it (a system chord, or the up of one it took),
    /// else false and the key goes on to macOS and AppKit. The tap's keys
    /// never reach `keyDown`, so nothing is sent twice.
    func takeSystemKey(_ key: RemoteTapKey) -> Bool {
        guard isActive else { return false }
        systemShortcuts.releaseChord = releaseChord
        guard let events = systemShortcuts.route(key, keyboard: &keyboard) else { return false }
        emit(events)
        return true
    }

    /// Ups for everything held; called on focus loss, mode change, release chord.
    func releaseAll() {
        scroll = RemoteScrollAccumulator()
        textRoutedKeys.removeAll()
        systemShortcuts.reset()
        emit(keyboard.releaseAll())
    }

    private func emit(_ events: [RemoteInputEvent]) {
        guard let sink, !events.isEmpty else { return }
        for event in events { sink.send(event) }
        onInput?()
    }

    /// Whether the selected input source can type ASCII (false for an IME
    /// such as Japanese kana input), for `keyboard.mode = auto`.
    nonisolated static func currentInputSourceIsASCIICapable() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable) else { return true }
        let value = Unmanaged<CFBoolean>.fromOpaque(raw).takeUnretainedValue()
        return CFBooleanGetValue(value)
    }

    /// The characters `keyCode` types on the current keyboard layout with the
    /// Shift, Option and Caps Lock of `modifiers`, dead keys typed as their
    /// accent; nil when the layout has no Unicode data.
    nonisolated static func currentLayoutCharacters(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return nil }
        var carbon = 0
        if modifiers.contains(.shift) { carbon |= shiftKey }
        if modifiers.contains(.option) { carbon |= optionKey }
        if modifiers.contains(.capsLock) { carbon |= alphaLock }
        var deadKeyState: UInt32 = 0
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        let status = bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            UCKeyTranslate(
                layout, keyCode, UInt16(kUCKeyActionDown), UInt32((carbon >> 8) & 0xFF), UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, chars.count, &length, &chars)
        }
        guard status == noErr else { return nil }
        return String(utf16CodeUnits: chars, count: length)
    }
}
