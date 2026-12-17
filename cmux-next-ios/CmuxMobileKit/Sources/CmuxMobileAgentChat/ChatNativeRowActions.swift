#if os(iOS)
import CmuxMobileDiff
import CmuxMobileMarkdown
import SwiftUI
import UIKit

/// What a native row does with taps and holds: the same intents as the SwiftUI row it stands in
/// for. A hold on an agent's row selects text; a row's own actions join the edit menu after Copy,
/// Look Up and Share (Aziz, 2026-12-03). A hold on the person's own message opens its menu, with
/// Select Text in it (Aziz, 2026-12-10).
@MainActor
enum ChatNativeRowActions {
    static func configure(_ actions: inout ChatNativeActions, row: ChatRow, context: ChatRowContext) {
        let store = context.store
        let surface = context.surface
        let disclosures = surface.disclosures
        switch row.kind {
        case .prompt(let text, _, let at, let isLast):
            let turnID = row.turnID
            actions.contextMenu = { selectText in
                promptMenu(turnID: turnID, text: text, at: at, isLast: isLast, context: context, selectText: selectText)
            }
            // Show more / Show less (`PromptFold`): the bubble opens and folds in place.
            actions.hit = { hit in
                guard case .toggle(let key) = hit else { return }
                let open = disclosures.isOpen(key) ?? false
                toggleDisclosure(context.foldHold, key: key, in: disclosures) { disclosures.set(key, !open) }
            }
            return
        case .tool(let call):
            let openFile = context.openFile
            actions.selectionMenu = { _ in
                var items: [UIMenuElement] = []
                if openFile.isAvailable {
                    for location in call.locations.prefix(5) {
                        items.append(UIAction(title: String(localized: "Open \((location.path as NSString).lastPathComponent)", bundle: .module),
                                              image: UIImage(systemName: "doc.text.magnifyingglass")) { _ in openFile(location.path, line: location.line) })
                    }
                }
                if let path = call.locations.first?.path {
                    items.append(UIAction(title: String(localized: "Copy Path", bundle: .module), image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = path })
                }
                return items
            }
        case .edit(let call, let files):
            let turnID = row.turnID
            let openDiff = context.openDiff
            let openFile = context.openFile
            actions.hit = { hit in
                switch hit {
                case .openDiff(let file):
                    Task { @MainActor in openDiff(await context.changeSet(turnID: turnID, fallbackID: call.id), file: file) }
                case .toggle(let key): toggleDisclosure(context.foldHold, key: key, in: disclosures) { disclosures.set(key, true) }
                default: break
                }
            }
            actions.selectionMenu = { pressed in
                // The card held (a snippet shows one card per file it edited).
                guard let file = files?.first(where: { $0.file.id == pressed })?.file ?? files?.first?.file else { return [] }
                var items: [UIMenuElement] = [
                    UIAction(title: String(localized: "Open Diff", bundle: .module), image: UIImage(systemName: "arrow.up.right.square")) { _ in
                        Task { @MainActor in openDiff(await context.changeSet(turnID: turnID, fallbackID: call.id), file: file.id) }
                    },
                ]
                if openFile.isAvailable, file.status != .deleted {
                    items.append(UIAction(title: String(localized: "Open File", bundle: .module), image: UIImage(systemName: "doc.text.magnifyingglass")) { _ in openFile(file.path) })
                }
                items.append(UIAction(title: String(localized: "Copy Path", bundle: .module), image: UIImage(systemName: "doc.on.doc")) { _ in UIPasteboard.general.string = file.path })
                return items
            }
            return
        case .editedFiles(let changes):
            let openDiff = context.openDiff
            actions.viewed = viewed(changes)
            actions.hit = { hit in
                if case .openDiff(let file) = hit { openDiff(changes, file: file) }
            }
            return
        case .actions(let turn, let isLast):
            actions.moreMenu = {
                var items: [UIMenuElement] = [
                    UIAction(title: String(localized: "Copy as Markdown", bundle: .module), image: UIImage(systemName: "text.document")) { _ in UIPasteboard.general.string = turn.answerMarkdown },
                    UIAction(title: String(localized: "Retry", bundle: .module), image: UIImage(systemName: "arrow.clockwise")) { _ in store.retry(turn) },
                ]
                // Retry with another model (`RetryModelChoice`), read when the menu opens.
                if !store.retryModels.isEmpty {
                    let models = store.retryModels.map { model in
                        UIAction(title: model.name, image: model.id == store.currentModelID ? UIImage(systemName: "checkmark") : nil) { _ in
                            store.retry(turn, model: model.id)
                        }
                    }
                    items.append(UIMenu(title: RetryModelChoice.title, image: UIImage(systemName: "arrow.triangle.2.circlepath"), children: models))
                }
                items += ChatPolishMenus.answerItems(turn: turn, store: store)
                var sections = [UIMenu(title: AgentTurn.menuTimestamp(turn.endedAt ?? turn.promptAt), options: .displayInline, children: items)]
                // The prompt's own rows, which its long-press menu held before transcript rows lost theirs.
                let prompt = turn.incoming == nil ? promptRows(turnID: turn.id, text: turn.prompt, isLast: isLast, context: context) : []
                if !prompt.isEmpty {
                    sections.append(UIMenu(title: AgentTurn.menuTimestamp(turn.promptAt), options: .displayInline, children: prompt))
                }
                return UIMenu(children: sections)
            }
            actions.hit = { hit in
                switch hit {
                case .copyAnswer: UIPasteboard.general.string = turn.answerMarkdown
                case .shareAnswer: ChatShare.present(turn.answerMarkdown)
                case .retry: store.retry(turn)
                default: break
                }
            }
            return
        case .worked(let line):
            // The line opens and closes in place (its state is the row's, a stopped turn's open by default).
            actions.hit = { hit in
                if case .toggle(let key) = hit { toggleDisclosure(context.foldHold, key: key, in: disclosures) { disclosures.set(key, !line.open) } }
            }
            return
        default:
            break
        }
        // A native line opens its disclosure through the transcript's hold and spring, as its
        // SwiftUI row's button does (`toggleDisclosure`): the tapped line stays where it is drawn,
        // and a chat following its newest row does not re-pin to it while the body opens.
        actions.hit = { hit in
            if case .toggle(let key) = hit { toggleDisclosure(context.foldHold, key: key, in: disclosures) { disclosures.set(key, true) } }
        }
    }

    /// The person's message's menu on a hold, under its time: Copy and Select Text, then Edit and
    /// Resend and Share, then Bookmark and Read Aloud (`promptRows`). Copy takes the whole message,
    /// folded or not.
    static func promptMenu(turnID: String, text: String, at: Date, isLast: Bool, context: ChatRowContext,
                           selectText: @escaping () -> Void, pasteboard: UIPasteboard = .general) -> UIMenu {
        let edit = promptRows(turnID: turnID, text: text, isLast: isLast, context: context)
        let editRows = edit.filter { ($0 as? UIAction)?.title == PromptMenuText.editAndResend }
        let rest = edit.filter { ($0 as? UIAction)?.title != PromptMenuText.editAndResend }
        return messageMenu(text: text, at: at, middle: editRows, last: rest, selectText: selectText, pasteboard: pasteboard)
    }

    /// A message of the person's own (a prompt, a message steered into a turn): its time as the
    /// title, Copy and Select Text, then `middle` and Share, then `last`.
    static func messageMenu(text: String, at: Date, middle: [UIMenuElement] = [], last: [UIMenuElement] = [],
                            selectText: @escaping () -> Void, pasteboard: UIPasteboard = .general) -> UIMenu {
        let first: [UIMenuElement] = [
            UIAction(title: PromptMenuText.copy, image: UIImage(systemName: "doc.on.doc")) { _ in pasteboard.string = text },
            UIAction(title: PromptMenuText.selectText, image: UIImage(systemName: "selection.pin.in.out")) { _ in selectText() },
        ]
        let share = UIAction(title: PromptMenuText.share, image: UIImage(systemName: "square.and.arrow.up")) { _ in ChatShare.present(text) }
        var sections = [UIMenu(options: .displayInline, children: first),
                        UIMenu(options: .displayInline, children: middle + [share])]
        if !last.isEmpty { sections.append(UIMenu(options: .displayInline, children: last)) }
        return UIMenu(title: AgentTurn.menuTimestamp(at), children: sections)
    }

    /// A prompt's own rows: Edit and Resend (the newest prompt in the composer; an earlier one in its
    /// own sheet, sent in a copy of the chat forked before it), then Bookmark and Read Aloud.
    static func promptRows(turnID: String, text: String, isLast: Bool, context: ChatRowContext) -> [UIMenuElement] {
        var items: [UIMenuElement] = []
        if isLast {
            items.append(UIAction(title: PromptMenuText.editAndResend, image: UIImage(systemName: "pencil")) { _ in context.editAndResend(turnID: turnID) })
        } else if context.canEditEarlier(turnID: turnID) {
            items.append(UIAction(title: PromptMenuText.editAndResend, image: UIImage(systemName: "pencil")) { _ in context.editEarlier(turnID: turnID) })
        }
        return items + ChatPolishMenus.promptItems(turnID: turnID, text: text, store: context.store)
    }

    /// The card's files that are marked viewed, by index.
    static func viewed(_ changes: DiffChangeSet) -> Set<Int> {
        Set(changes.files.indices.filter { DiffViewedStore.shared.isViewed(key: viewedKey(changes.files[$0], in: changes.id)) })
    }

    /// `DiffViewedStore.key(for:)`: the file's content hash is computed once per content
    /// (`DiffFile.contentHash`), so the key follows every change and needs no cache here.
    static func viewedKey(_ file: DiffFile, in changeSetID: String) -> String {
        DiffViewedStore.key(for: file)
    }
}

/// The titles of a message's menu rows (the native menu's and the SwiftUI bubble's).
enum PromptMenuText {
    static let copy = String(localized: "Copy", bundle: .module)
    static let selectText = String(localized: "Select Text", bundle: .module)
    static let share = String(localized: "Share", bundle: .module)
    static let editAndResend = String(localized: "Edit and Resend", bundle: .module)
    static let retry = String(localized: "Retry", bundle: .module)
}

/// The chat polish rows of the prompt and answer menus: Bookmark (a prompt), Pin (an
/// answer) and Read Aloud, read when the menu opens.
@MainActor
enum ChatPolishMenus {
    static func promptItems(turnID: String, text: String, store: AgentChatStore) -> [UIMenuElement] {
        var items: [UIMenuElement] = []
        if let turn = store.turns.first(where: { $0.id == turnID }), store.canBookmark(turn) {
            let marked = store.isBookmarked(turn)
            items.append(UIAction(title: marked ? String(localized: "Remove Bookmark", bundle: .module) : String(localized: "Bookmark", bundle: .module),
                                  image: UIImage(systemName: marked ? "bookmark.slash" : "bookmark")) { _ in store.toggleBookmark(turn) })
        }
        items.append(readAloud(ChatReadAloud.id(chat: store.summary.id, turn: turnID, prompt: true), markdown: text))
        return items
    }

    static func answerItems(turn: AgentTurn, store: AgentChatStore) -> [UIMenuElement] {
        var items: [UIMenuElement] = []
        if store.canPin(turn) {
            let pinned = store.isPinned(turn)
            items.append(UIAction(title: pinned ? String(localized: "Unpin", bundle: .module) : String(localized: "Pin", bundle: .module),
                                  image: UIImage(systemName: pinned ? "pin.slash" : "pin")) { _ in store.togglePin(turn) })
        }
        if !turn.answerMarkdown.isEmpty {
            items.append(readAloud(ChatReadAloud.id(chat: store.summary.id, turn: turn.id, prompt: false), markdown: turn.answerMarkdown))
        }
        return items
    }

    private static func readAloud(_ id: String, markdown: String) -> UIAction {
        let reading = ChatReadAloud.shared.isReading(id)
        return UIAction(title: reading ? String(localized: "Stop Reading", bundle: .module) : String(localized: "Read Aloud", bundle: .module),
                        image: UIImage(systemName: reading ? "stop.circle" : "speaker.wave.2")) { _ in
            ChatReadAloud.shared.toggle(id, markdown: markdown)
        }
    }
}
#endif
