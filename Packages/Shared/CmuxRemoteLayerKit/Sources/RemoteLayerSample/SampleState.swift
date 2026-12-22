import AppKit
import CmuxRemoteLayerKit

/// What a pane of the sample keeps through cmux, so two panes of its one process show two states and each comes back as
/// it was: its presses, checkbox, slider and typed text are the tab's own; the menu is one value all its panes share.
extension SampleView {
    private enum Key {
        static let presses = "presses", checked = "checked", level = "level", text = "text", choice = "choice"
    }

    /// Shows what the pane and the helper saved, then saves each change.
    func keep(in surface: RemoteLayerSurface, shared: RemoteLayerStorage) {
        let mine = surface.storage
        if let link = surface.link { log("link: \(link.absoluteString)") }
        log(mine.isPersistent ? "storage: \(mine.keys.count) saved values" : "storage: not kept (\(mine.temporaryReason ?? "no answer"))")
        showSaved(mine)
        showChoice(shared)
        save = { [weak self, weak mine, weak shared] in
            guard let self, let mine, let shared else { return }
            mine.set(presses, for: Key.presses)
            mine.set(checkbox.state == .on, for: Key.checked)
            mine.set(slider.doubleValue, for: Key.level)
            mine.set(field.stringValue, for: Key.text)
            shared.set(popup.titleOfSelectedItem, for: Key.choice)
        }
        mine.onError = { [weak self] in self?.log("storage: \($0.message)") }
        // The menu of this pane follows a choice made in another.
        shared.observe(self) { [weak self, weak shared] _ in
            guard let self, let shared else { return }
            showChoice(shared)
        }
    }

    private func showSaved(_ mine: RemoteLayerStorage) {
        presses = mine.value(for: Key.presses) ?? 0
        button.title = presses == 0 ? "Press Me" : "Pressed \(presses)"
        checkbox.state = mine.value(for: Key.checked) == true ? .on : .off
        slider.doubleValue = mine.value(for: Key.level) ?? 0.5
        field.stringValue = mine.value(for: Key.text) ?? ""
    }

    private func showChoice(_ shared: RemoteLayerStorage) {
        if let choice: String = shared.value(for: Key.choice), popup.titleOfSelectedItem != choice { popup.selectItem(withTitle: choice) }
    }
}
