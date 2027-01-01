import AppKit
import CmuxNextIcons

/// "Extension crashed, click to reload": while an extension of
/// the tab's profile is terminated (its process crashed or was killed), the
/// toolbar shows a warning button before the Extensions button. Clicking it
/// reloads every crashed extension.
@MainActor
final class ExtensionCrashIndicator {
    // retry-prompt-ok: an accessibility identifier; the crash button reloads a crashed extension only on a click (crash loop)
    static let identifier = "browser.extensions.crashed"
    private let trampoline = MenuTrampoline()
    private weak var store: BrowserExtensionStore?
    private(set) var buttonCreated = false
    private var appliedLabel: String?
    var onSetIcon: (@MainActor () -> Void)?
    private(set) lazy var button: ChromeIconButton = {
        buttonCreated = true
        let button = ChromeIconButton(icon: .browserToolbarExtensionsCrashed, label: "",
                                      action: #selector(MenuTrampoline.fire), target: trampoline, toolbar: true)
        button.setAccessibilityIdentifier(Self.identifier)
        return button
    }()

    init() {
        // retry-prompt-ok: an extension that crashed may crash again; reloading it by itself could loop a crashing
        // background process (Chrome also waits for the click).
        trampoline.action = { [weak self] in self?.reloadCrashed() }
    }

    /// Shows or hides the button in `slot`, just before `puzzle`.
    func update(store: BrowserExtensionStore?, in slot: NSStackView, before puzzle: NSView) {
        self.store = store
        apply(crashedNames: store?.crashed.map(\.name) ?? [], in: slot, before: puzzle)
    }

    func apply(crashedNames: [String], in slot: NSStackView, before puzzle: NSView) {
        guard !crashedNames.isEmpty else {
            guard buttonCreated else { return }
            if slot.arrangedSubviews.contains(button) {
                slot.removeArrangedSubview(button)
                button.removeFromSuperview()
            }
            appliedLabel = nil
            return
        }
        let arranged = buttonCreated && slot.arrangedSubviews.contains(button)
        let label = Strings.extensionsCrashed(crashedNames)
        if appliedLabel != label {
            appliedLabel = label
            button.setIcon(.browserToolbarExtensionsCrashed, label: label)
            onSetIcon?()
        }
        let target = slot.arrangedSubviews.firstIndex(of: puzzle) ?? slot.arrangedSubviews.count
        if let current = slot.arrangedSubviews.firstIndex(of: button), current == target - 1 { return }
        if arranged { slot.removeArrangedSubview(button) }
        slot.insertArrangedSubview(button, at: slot.arrangedSubviews.firstIndex(of: puzzle) ?? slot.arrangedSubviews.count)
    }

    func reloadCrashed() {
        guard let store else { return }
        for info in store.crashed { _ = store.reload(info.id) }
    }
}
