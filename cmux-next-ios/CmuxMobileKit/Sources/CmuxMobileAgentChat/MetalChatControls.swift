// DEBUG and Demo builds only: the Metal transcript prototype (CmuxMetalTranscript) behind `chat.metal`.
#if DEBUG && os(iOS)
import CmuxAgentQuestion
import CmuxMetalTranscript
import CmuxMobileModel
import UIKit

/// The Metal transcript's controls (`PhoneChatPresenter` places them) run what the UIKit list's rows run for the
/// same tap: a disclosure through `ChatNativeRowActions` (the row's `hit`), the action row's copy, share, retry and
/// More menu, an edit's or the edited-files card's diff, a sent file or image full screen, a permission's choices,
/// and a pending question's card (`AgentQuestionCardState`, as `QuestionCard` drives it).
extension MetalChatTranscript {
    func control(_ itemID: String, _ action: String) {
        guard let target = targets[itemID] else { return }
        switch target {
        case .attachment(let attachment, let all):
            open(attachment, in: all)
        case .message(let row, let cards):
            // A code card's copy button or its "Show all N lines": the card is the fence the tapped block is in.
            guard let index = fence(of: itemID), cards.indices.contains(index) else { return }
            if action == "copyCode" {
                UIPasteboard.general.string = cards[index].code
            } else if action == "showAllCode" {
                surface.disclosures.set("code-\(cards[index].rowID)", true)
            } else {
                hit(row, .copyAnswer(symbol: 0))
            }
        case .editFile(let row, let fileID):
            guard case .edit(let call, _) = row.kind else { return }
            hit(row, action == "showAll" ? .toggle("diff-\(call.id)") : .openDiff(fileID: fileID))
        case .row(let row):
            if action.hasPrefix("q:") {
                answer(row, action)
                return
            }
            switch action {
            case "toggle": toggle(row)
            case "choices": surface.showPermissionChoices()
            case "copy": hit(row, .copyAnswer(symbol: 0))
            case "share": hit(row, .shareAnswer)
            case "retry": hit(row, .retry)
            case "more": more(row)
            case "openDiff": hit(row, .openDiff(fileID: nil))
            default:
                // An edited-files card's file: `openDiff:<index>`.
                guard action.hasPrefix("openDiff:"), let index = Int(action.dropFirst("openDiff:".count)),
                      case .editedFiles(let changes) = row.kind, changes.files.indices.contains(index) else { return }
                hit(row, .openDiff(fileID: changes.files[index].id))
            }
        }
    }

    /// Which fence of its item (from 0) the tapped control's block is in.
    private func fence(of itemID: String) -> Int? {
        let document = view.surface.document
        guard let block = view.controlBlock, let item = document.items.firstIndex(where: { $0.id == itemID }) else { return nil }
        let range = document.itemRange(ofItem: item)
        guard range.contains(block) else { return nil }
        let starts = document.blocks[range.lowerBound...block].filter { $0.kind == .codeLine && $0.flags.contains(.firstInGroup) }
        return starts.isEmpty ? nil : starts.count - 1
    }

    /// The row's own tap handler, configured as the UIKit list configures its cell.
    private func hit(_ row: ChatRow, _ hit: ChatNativeLayout.Hit) {
        guard let context = context() else { return }
        var actions = ChatNativeActions()
        ChatNativeRowActions.configure(&actions, row: row, context: context)
        actions.hit(hit)
    }

    /// A "Worked for" line opens and closes through its row's handler; a tool group opens through its row's
    /// handler (UIKit's group then closes from its own body) and closes here.
    private func toggle(_ row: ChatRow) {
        switch row.kind {
        case .worked(let line):
            hit(row, .toggle(line.id))
        case .toolGroup(let calls, _):
            let key = "group-\(calls.first?.id ?? "")"
            if surface.disclosures.isOpen(key) == true {
                surface.disclosures.set(key, false)
            } else {
                hit(row, .toggle(key))
            }
        default:
            break
        }
    }

    /// The action row's More menu (`ChatNativeRowActions`' `moreMenu`), from a button over the tapped glyph, as the
    /// UIKit row shows it.
    private func more(_ row: ChatRow) {
        guard let context = context(), let frame = view.controlFrame else { return }
        var actions = ChatNativeActions()
        ChatNativeRowActions.configure(&actions, row: row, context: context)
        guard let menu = actions.moreMenu else { return }
        let button = moreButton ?? {
            let button = UIButton(type: .custom)
            button.showsMenuAsPrimaryAction = true
            button.isAccessibilityElement = false
            view.addSubview(button)
            moreButton = button
            return button
        }()
        button.frame = frame
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { completion in completion(menu().children) }])
        button.performPrimaryAction()
    }

    /// A sent file or image, full screen, swiping through the message's other attachments (`SentAttachments`).
    private func open(_ attachment: AgentAttachment, in all: [AgentAttachment]) {
        guard let context = context(), var presenter = view.window?.rootViewController else { return }
        while let presented = presenter.presentedViewController { presenter = presented }
        SentAttachments.preview(attachment, in: all, loader: context.attachmentLoader).present(from: presenter)
    }

    /// A pending question's card: a tap on an option, Back, Next, Answer or Decline, through the card's reducer.
    private func answer(_ row: ChatRow, _ action: String) {
        guard case .question(let question) = row.kind, question.isPending else { return }
        if action == "q:decline" {
            store.decline(question)
            return
        }
        let input: AgentQuestionCardState.Input
        switch action {
        case "q:back": input = .previousItem
        case "q:next": input = .nextItem
        case "q:submit": input = .submit
        default:
            guard action.hasPrefix("q:row:"), let row = Int(action.dropFirst("q:row:".count)) else { return }
            input = .click(row: row)
        }
        var state = questions[question.id] ?? Self.cardState(question)
        let effect = state.send(input)
        questions[question.id] = state
        if case .submit(let answer) = effect {
            QuestionDraftStore.shared.clear(question.id)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            store.answer(question, with: answer)
        } else {
            QuestionDraftStore.shared.save(QuestionDraft(state), for: question.id)
            UISelectionFeedbackGenerator().selectionChanged()
        }
        reload()
    }

    /// A card's state where the person left it (a relaunch brings back a partly answered question).
    static func cardState(_ question: AgentQuestion) -> AgentQuestionCardState {
        QuestionDraftStore.shared.draft(for: question.id)?.restore(into: question) ?? AgentQuestionCardState(question: question)
    }

    /// Before a build: each kept card state takes its question's newest version (an answer that arrived from the
    /// Mac), and a question no longer shown drops its state.
    func keepQuestions(_ built: [ChatTurnRows]) {
        var shown: [String: AgentQuestion] = [:]
        for turn in built {
            for row in turn.rows {
                if case .question(let question) = row.kind, question.isPending { shown[question.id] = question }
            }
        }
        var kept: [String: AgentQuestionCardState] = [:]
        for (id, question) in shown {
            var state = questions[id] ?? Self.cardState(question)
            state.update(question)
            kept[id] = state
        }
        questions = kept
    }
}
#endif
