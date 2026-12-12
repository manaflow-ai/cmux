import AppKit
public import CmuxNextActions
import CmuxNextHomeModel

/// State for the composer's opening + menu: its current rows and in-flight clipboard read task.
@MainActor
final class HomePlusMenuState {
    var items: [[HomePlusMenuItem]] = []
    // task-owner: this view's opening + menu; replaced on re-click and cancelled by stop()
    var task: Task<Void, Never>?

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// The composer's + button opens the + menu (`HomePlusMenu`): Attach Files or Images… (the
/// file picker, as before), then the recent clipboard (`HomeClipboardHistory`) when
/// `home.clipboardHistory` is on. A text row goes in at the caret; a picture row is attached
/// through the same intake as a paste.
extension HomeNativeTranscriptView {
    public func installPlusMenuActions(_ registry: ActionRegistry) {
        let prefix = "home.plusMenu.\(conversationID.rawValue)"
        plusMenuRow = { [weak self] section, row, title in
            let actionID = ActionID(rawValue: "\(prefix).\(section).\(row)")
            registry.register(Action(id: actionID, title: title) { [weak self] in
                self?.performPlusMenuItem(section: section, row: row)
            })
            return registry.makeMenuItem(for: actionID)
        }
    }

    func connectPlusMenu() {
        transcript.onPlusMenu = { [weak self] anchor in self?.showPlusMenu(above: anchor) }
    }

    /// The + menu above `anchor` (the + button). Without an attachment intake there is nothing to
    /// offer; with no clipboard rows (the history off or empty) the + opens the file picker at once,
    /// as before, rather than a menu of one row. Without a ``clipboardHistory`` (a composer the app
    /// gave none) there are no clipboard rows.
    func showPlusMenu(above anchor: NSView) {
        guard attachmentPreparer != nil else { return }
        let rows = max(0, Int(HomeTunables.plusMenuClipboardRows.value.rounded()))
        guard let history = clipboardHistory, rows > 0 else { pickFiles(); return }
        plusMenu.cancel()
        // task-owner: plusMenu.task; one off-main clipboard read per + click, cancelled on re-click or stop().
        plusMenu.task = Task { [weak self, weak anchor] in
            let clipboard = await history.recent(rows)
            guard !Task.isCancelled, let self, let anchor, anchor.window != nil else { return }
            self.plusMenu.task = nil
            guard !clipboard.isEmpty else { self.pickFiles(); return }
            let model = HomePlusMenuModel.sections(clipboard: clipboard)
            self.plusMenu.items = model.sections
            let menu = HomePlusMenu.make(model, thumbnail: { history.thumbnail(for: $0) }, row: { [weak self] _, section, row, title in
                self?.plusMenuRow?(section, row, title)
            }) { [weak self] item in
                self?.choosePlusMenuItem(item)
            }
            HomePlusMenu.popUp(menu, above: anchor)
        }
    }

    /// A chosen + menu row.
    public func performPlusMenuItem(section: Int, row: Int) {
        guard plusMenu.items.indices.contains(section), plusMenu.items[section].indices.contains(row) else { return }
        choosePlusMenuItem(plusMenu.items[section][row])
    }

    private func choosePlusMenuItem(_ item: HomePlusMenuItem) {
        switch item {
        case .attachFiles:
            pickFiles()
        case .clipboard(let entry):
            switch entry.content {
            case .text(let text):
                transcript.insertIntoPrimaryInput(text)
            case .image(let data, let type):
                attach([.data(data, typeIdentifier: type)])
                transcript.focusPrimaryInputForTyping()
            }
        }
    }
}
