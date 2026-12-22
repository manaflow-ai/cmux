public import AppKit

/// Who has cmux's shortcuts in an any-content pane (PROTOCOL.md, "cmux's shortcuts").
public nonisolated enum RemoteLayerShortcutsState: String, Equatable, Sendable {
    /// cmux, as in every pane: its key router takes each key bound to a cmux action before the helper sees it.
    case cmux
    /// The helper, while its pane has the keyboard: the person let this helper take them, and the pane's bar says so.
    case helper
    /// cmux again, in this pane: the person pressed ``RemoteLayerShortcutsReturnKey`` here.
    case returned
}

/// The one key that always gives cmux's shortcuts back to cmux: Option-Command-Return, the key cmux already keeps from
/// a web page in browser focus mode (Toggle Browser Focus Mode, which has nothing to act on in a helper's pane). The
/// key router reads it before any binding and before the pane's view, so no helper sees it, takes it or rebinds it.
public nonisolated struct RemoteLayerShortcutsReturnKey {
    public nonisolated init() {}
    /// Return, on every keyboard layout; the keypad's Enter (76) counts as it.
    public static let keyCode: UInt16 = 36
    public static let modifiers: NSEvent.ModifierFlags = [.option, .command]
    /// As the card and the bar name it.
    public static let symbols = "⌥⌘↩"

    public static func matches(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        (keyCode == Self.keyCode || keyCode == 76)
            && modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]) == Self.modifiers
    }
}

/// One pane's part in a helper taking cmux's shortcuts. Off unless all of this holds, each read anew at every key:
/// the code running in the pane is a helper the person added, sealed, and not in Preview (``helper``); the person's
/// word on cmux's card lets that helper take them now (``lets``, the app's list); the helper is running (not starting,
/// not responding, ended or crashed); the person has not taken them back here (``returned``); and the pane's view has
/// the keyboard. Nothing a helper sends sets any of it: no message of the wire protocol and no control method does.
@MainActor
final class RemoteLayerPaneShortcuts {
    /// The helper the person added whose sealed code runs in the pane now (``RemoteLayerHelperHandle/sealedHelper``);
    /// nil for any other code, and until a start is admitted.
    var helper: RemoteLayerAddedHelper?
    /// The person took the shortcuts back in this pane; they stay cmux's until the keyboard next comes to the pane, or
    /// Resume on its bar.
    var returned = false
    /// Whether the person's word lets `helper` take cmux's shortcuts now; with none set, it never does.
    var lets: (RemoteLayerAddedHelper) -> Bool = { _ in false }
    /// Stop Allowing on the pane's bar: the app takes the person's word back for this helper.
    var onStop: ((RemoteLayerAddedHelper) -> Void)?
}

extension RemoteLayerPaneSession {
    /// A start was admitted: the build in Preview, if it is one, and the helper the person's word on shortcuts is about.
    func admitted(_ handle: RemoteLayerHelperHandle) {
        setPreview(handle.preview, notSealed: handle.previewNotSealed)
        shortcuts.helper = handle.preview == nil ? handle.sealedHelper : nil
        shortcuts.returned = false
        showShortcuts()
    }

    /// Who has cmux's shortcuts in this pane (`remoteLayer.state`'s `shortcuts`, the pane's bar).
    public var shortcutsState: RemoteLayerShortcutsState {
        guard phase == .running, preview == nil, let helper = shortcuts.helper, shortcuts.lets(helper) else { return .cmux }
        return shortcuts.returned ? .returned : .helper
    }

    /// Whether a key bound to a cmux action goes to the helper now instead of running: ``shortcutsState`` is the
    /// helper's and the pane's view has its window's keyboard.
    public var takesShortcuts: Bool { shortcutsState == .helper && view.window?.firstResponder === view }

    /// The person pressed ``RemoteLayerShortcutsReturnKey``: cmux has its shortcuts in this pane again. Whether the
    /// key was this pane's to take: its helper had them, or the person has just taken them back here (a second press
    /// or a key repeat is cmux's too, never the helper's).
    @discardableResult
    public func returnShortcuts() -> Bool {
        guard shortcutsState != .cmux else { return false }
        guard !shortcuts.returned else { return true }
        shortcuts.returned = true
        showShortcuts()
        return true
    }

    /// Resume on the pane's bar, or the keyboard came to the pane: a helper the person lets take them has them again.
    func resumeShortcuts() {
        guard shortcuts.returned else { return }
        shortcuts.returned = false
        showShortcuts()
    }

    /// Stop Allowing on the pane's bar.
    func stopShortcuts() {
        if let helper = shortcuts.helper { shortcuts.onStop?(helper) }
    }

    /// The pane's bar shows who has the shortcuts (the phase, the person's word or their taking back changed).
    func showShortcuts() {
        view.shortcutsBar.show(shortcutsState, name: name)
    }
}

extension RemoteLayerPaneView {
    /// The bar the tab shows above the pane while its helper may take cmux's shortcuts (``RemoteLayerShortcutsBar``):
    /// cmux's own view beside the helper's picture, which the helper cannot draw over, move or hide.
    public var topBar: NSView { shortcutsBar }
    /// ``RemoteLayerPaneSession/takesShortcuts``, for the key router.
    public var takesShortcuts: Bool { session?.takesShortcuts ?? false }
    /// ``RemoteLayerPaneSession/returnShortcuts()``, for the key router.
    @discardableResult
    public func returnShortcuts() -> Bool { session?.returnShortcuts() ?? false }
}

nonisolated extension RemoteLayerHelperLauncher {
    /// The helper the person added that `read` is the code of, when macOS keeps that code to what its signer vouches
    /// for (``RemoteLayerCode/sealed``): the only code the person's word on cmux's shortcuts reaches. Nil for cmux's own
    /// code, code in Preview, and added code that is not sealed (shown on the person's word for one start: what runs
    /// beside it is not what they answered about). Off the main thread.
    func sealedHelper(_ read: Result<RemoteLayerCode, RemoteLayerSignatureProblem>) -> RemoteLayerAddedHelper? {
        guard let approvals, case .success(let code) = read, code.sealed, !ownCode.owns(code),
              case .added(let entry) = approvals.verdict(for: code) else { return nil }
        return entry
    }
}
