#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDesign
import CmuxMobileSupport
import CmuxMobileDiff
import CmuxMobileMarkdown
import CmuxSpinner
import SwiftUI
import UIKit

/// What a transcript cell needs from its chat beyond its row: the store and surface for
/// intents (read only inside actions, so a cell never observes the transcript), and the
/// environment the old single-view transcript set on its rows.
@MainActor
final class ChatRowContext {
    let store: AgentChatStore
    let surface: AgentChatSurface
    /// The turns the transcript shows (the store's, or a subagent's transcript).
    let turns: () -> [AgentTurn]
    var openDiff = OpenDiffAction { _, _ in }
    var openFile = OpenFileAction { _, _ in }
    var attachmentLoader = AttachmentLoader { _ in nil }
    /// Override for opening a link in a transcript row (used by tests); nil routes via `ChatLinkRouter`
    /// (`cmux://` in-app, `FileLink` in preview, `http(s)` / system schemes via `UIApplication.shared.open`).
    var openLink: ((URL) -> ChatLinkRouter.Outcome)?

    @discardableResult
    func open(_ url: URL) -> ChatLinkRouter.Outcome {
        if let openLink { return openLink(url) }
        return ChatLinkRouter.open(url, openFile: { [openFile] path, line in
            openFile(path, line: line)
        })
    }

    var openURL: OpenURLAction {
        OpenURLAction { [weak self] url in
            guard let self else { return .discarded }
            return self.open(url) == .ignored ? .discarded : .handled
        }
    }
    /// A tapped disclosure holds its line while it opens or closes (the dock sets it).
    var foldHold = TranscriptFoldHold(begin: {}, end: {})
    /// A subagent row tapped in a nested-subagent card: the chat pushes its transcript (the
    /// surface's parity route); a subagent's own transcript pushes the nested one itself.
    var openSubagent: ((String) -> Void)?

    init(store: AgentChatStore, surface: AgentChatSurface, turns: (() -> [AgentTurn])? = nil) {
        self.store = store
        self.surface = surface
        self.turns = turns ?? { [unowned store] in store.turns }
    }

    /// The words of agent message `messageID` (Copy, Share): its reply only, never the reasoning a
    /// model wrote into its text (InlineThoughts). A piece of a split message (`<id>:said-<n>`) is
    /// read from its message.
    func messageText(_ messageID: String) -> String {
        let base = messageID.range(of: ":said-").map { String(messageID[..<$0.lowerBound]) } ?? messageID
        for turn in turns().reversed() {
            for case .message(let id, let markdown) in turn.items where id == base { return InlineThoughts.reply(markdown) }
        }
        return ""
    }

    /// A user bubble's Edit and Resend: the message goes into the composer to edit and is
    /// sent from there. A draft already in the composer is never replaced without asking.
    func editAndResend(turnID: String) {
        guard let turn = turns().last(where: { $0.id == turnID }) else { return }
        if surface.editAndResend(turn, store: store) { return }
        ChatReplaceDraft.present { [self] copyFirst in
            if copyFirst { UIPasteboard.general.string = surface.text }
            surface.loadForEditing(turn.prompt, permissionPending: store.pendingPermission != nil)
        }
    }

    /// Whether an earlier prompt's Edit and Resend is offered: a workspace tab's chat that
    /// can fork before it (the Mac's Edit and Resend, cx-ncc.60).
    func canEditEarlier(turnID: String) -> Bool {
        guard surface.tabActions != nil, let turn = turns().last(where: { $0.id == turnID }) else { return false }
        return store.editForkSeq(for: turn) != nil
    }

    /// An earlier prompt's Edit and Resend: its own sheet (the composer's draft stays).
    func editEarlier(turnID: String) {
        guard let turn = turns().last(where: { $0.id == turnID }) else { return }
        surface.editEarlier(turn, store: store)
    }

    /// The turn's changes when a diff opens (cached, else computed for the tap).
    func changeSet(turnID: String, fallbackID: String) async -> DiffChangeSet {
        guard let turn = turns().last(where: { $0.id == turnID }) else {
            return DiffChangeSet(id: fallbackID, title: "Changes", subtitle: "", files: [])
        }
        return await store.diffs.changeSetReady(for: turn) ?? DiffChangeSet(id: fallbackID, title: "Changes", subtitle: "", files: [])
    }
}

/// One transcript row, drawn by the same views the turn layout used.
struct ChatRowView: View {
    let row: ChatRow
    let context: ChatRowContext

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.openDiff, context.openDiff)
            .environment(\.openSessionFile, context.openFile)
            .environment(\.attachmentLoader, context.attachmentLoader)
            .environment(\.openURL, context.openURL)
            .environment(\.chatDisclosures, context.surface.disclosures)
            .environment(\.loadFullToolOutput, LoadFullToolOutputAction { [store = context.store] call in await store.loadFullOutput(of: call) })
            .environment(\.transcriptFoldHold, context.foldHold)
    }

    @ViewBuilder
    private var content: some View {
        let store = context.store
        switch row.kind {
        case .sessionStart(let date, let earlier):
            Text(ChatRow.sessionLine(date, earlier: earlier))
                .font(.footnote)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
                .padding(.bottom, 20)
        case .prompt(let text, let attachments, let at, let isLast):
            UserBubble(prompt: text, attachments: attachments, foldKey: PromptFold.key(rowID: row.id),
                       menu: UserBubbleMenu(text: text, at: at, turnID: row.turnID, isLast: isLast, context: context))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .chiefContext(let text, let lines):
            ChiefContextRow(context: text, lines: lines, id: row.id)
        case .incoming(let incoming, let attachments, let at):
            AgentIncomingCard(incoming: incoming, attachments: attachments, at: at, foldRowID: row.id)
        case .steer(let message):
            if let incoming = message.incoming {
                AgentIncomingCard(incoming: incoming, attachments: message.attachments, at: message.at, foldRowID: row.id)
            } else {
                UserBubble(prompt: message.text, attachments: message.attachments, foldKey: PromptFold.key(rowID: row.id),
                           menu: UserBubbleMenu(text: message.text, at: message.at, context: context))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        case .block(_, let block):
            MarkdownBlockRow(block: block)
        case .thought(let text, let isLive):
            ThoughtRow(text: text, isLive: isLive, id: row.id)
        case .worked(let line):
            WorkedLine(line: line)
        case .missingSteps(let missing):
            MissingStepsRow(turnID: row.turnID, missing: missing, store: store)
        case .tool(let call):
            ToolRowView(call: call)
        case .toolGroup(let calls, let turnRunning):
            ToolGroupView(calls: calls, turnRunning: turnRunning)
        case .edit(let call, let files):
            if call.isRunning {
                ToolRowView(call: call)
            } else {
                let turnID = row.turnID
                DiffSnippet(call: call, previews: files) { await context.changeSet(turnID: turnID, fallbackID: call.id) }
            }
        case .permission(let record, let offersChoices):
            let surface = context.surface
            PermissionCard(record: record, agentName: store.summary.agentName, macName: store.summary.macName,
                           showChoices: offersChoices ? { withAnimation(.cmuxMobileSmooth.unlessReduceMotion) { surface.showPermissionChoices() } } : nil)
        case .question(let question):
            VStack(alignment: .leading, spacing: 10) {
                QuestionCard(question: question) { store.answer(question, with: $0) }
                if question.isPending, question.source.rejectOption != nil {
                    // A phone's answer can be refused (only the Mac may answer); a decline always goes through.
                    Button("Decline") { store.decline(question) }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
            }
        case .subagents(let ids):
            let surface = context.surface
            let open = context.openSubagent
            SubagentGroupCard(ids: ids, store: store) { id in
                if let open { open(id) } else { surface.parityRoute = .subagent(id) }
            }
        case .working(let label, let since):
            // The thinking indicator beside the shimmering label, as the Chief's status line draws
            // its typing dots: the turn's first token has not come yet.
            HStack(spacing: 8) {
                CmuxSpinner(size: 22, role: .thinking)
                WorkingLabel(label, since: since)
            }
            .frame(minHeight: 28)
        case .editedFiles(let changes):
            EditedFilesCard(changeSet: changes)
        case .stopped:
            Text("Stopped").font(.footnote).foregroundStyle(.tertiary)
        case .subagentOf(let parent):
            SubagentOfPill(parent: parent)
        case .subagentFooter(let footer):
            HStack(spacing: 8) {
                SubagentStateGlyph(state: footer.glyph)
                Text(footer.text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("chat.subagent.footer")
            }
            .padding(.top, 4)
        case .failed(_, let errorText):
            let failure = TurnFailureCopy.cached(message: errorText, harness: store.summary.harness, harnessName: store.summary.agentName)
            let turn = store.turns.last { $0.id == row.turnID }
            // The latest failed turn retries through acpmux (its input and context kept).
            FailureCard(title: "Agent stopped", message: failure.sentence, detail: failure.detail,
                        canRetry: turn.map { store.canRetryFailedTurn($0) } ?? false,
                        retryWith: turn.flatMap { RetryModelChoice(store: store, turn: $0) },
                        leadsWithContinue: turn?.continuesAfterFailure ?? false) {
                if let turn { store.retryFailedTurn(turn) }
            }
        case .nextStep(let ask, let answer, let canAnswer):
            NextStepCard(ask: ask, answer: answer, canAnswer: canAnswer) { option in
                // The answer goes as the next prompt (`session/prompt`), in the agent's own words,
                // quoting the ask it answers as the Mac's card does.
                store.send(prompt: ask.answerPrompt(option.label, asker: store.summary.agentName))
            }
        case .whoElse(let id, let call):
            WhoElseCard(id: id, call: call, open: openWhoElse)
        case .notice(let notice):
            NoticeLine(notice: notice)
        case .backgroundLine(let line):
            BackgroundTaskLine(line: line)
        case .actions(let turn, let isLast):
            AnswerActionRow(turn: turn, isLast: isLast, insetsTargets: false, retryWith: RetryModelChoice(store: store, turn: turn),
                            polish: ChatPolishMenuButtons(store: store, turnID: turn.id, prompt: nil),
                            prompt: PromptMenuButtons(turn: turn, isLast: isLast, context: context)) {
                store.retry(turn)
            }
        }
    }

    /// A who-else session opens as a tab of this workspace by its id; a peer's session stays a
    /// name (a phone can't route to another machine's acpmux). Its own member: inline in
    /// `content`'s switch, the closure was past what the type checker solves in time.
    private var openWhoElse: (@MainActor (WhoElseCall.Session) -> Void)? {
        guard !context.store.source.isReadOnly, let open = context.surface.tabActions?.openSession else { return nil }
        return { session in
            Task { @MainActor in await open(session.sessionId, session.harness, session.title) }
        }
    }
}

/// One block of an agent message. A hold selects its text; the message's Copy and Share are the
/// answer's action row (no agent row has a long-press menu, Aziz 2026-12-03). Math, which the web
/// renderer draws, has no text to select a range of: a hold selects the block whole, with Copy
/// (its TeX) and Share.
struct MarkdownBlockRow: View {
    let block: MarkdownBlock

    var body: some View {
        MarkdownBlockView(block: block, margin: 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .overlay {
                if let source = Self.wholeBlockSource(block.kind) { WholeBlockSelection(text: source) }
            }
    }

    /// The text a hold on a web-drawn block copies: display math as the message wrote it, a
    /// paragraph with inline math as its markdown. nil: the block's text selects in place.
    static func wholeBlockSource(_ kind: MarkdownBlock.Kind) -> String? {
        guard kind.needsWebRenderer else { return nil }
        switch kind {
        case .math(let tex): return "$$\n\(tex)\n$$"
        case .paragraph(let text): return text
        default: return nil
        }
    }
}

/// A hold on a block drawn without selectable text (math): the block is selected whole, tinted as
/// a selection is, with the edit menu's Copy and Share. A tap elsewhere or a scroll ends it.
struct WholeBlockSelection: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> WholeBlockSelectionView { WholeBlockSelectionView() }

    func updateUIView(_ view: WholeBlockSelectionView, context: Context) { view.text = text }
}

@MainActor
final class WholeBlockSelectionView: UIView, @MainActor UIEditMenuInteractionDelegate {
    static let identifier = "chat.wholeBlockSelection"
    var text = ""
    /// Where Copy writes (tests hand in a named one).
    var pasteboard: UIPasteboard = .general
    private lazy var menu = UIEditMenuInteraction(delegate: self)
    private let press = UILongPressGestureRecognizer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.cornerRadius = 6
        layer.cornerCurve = .continuous
        addInteraction(menu)
        press.minimumPressDuration = InPlaceTextSelection.pressDuration
        press.addTarget(self, action: #selector(pressed(_:)))
        addGestureRecognizer(press)
        // The web view under it reads the math to VoiceOver.
        isAccessibilityElement = false
        accessibilityIdentifier = Self.identifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var isSelected: Bool { backgroundColor != .clear }

    @objc private func pressed(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began, !text.isEmpty else { return }
        select()
    }

    /// Tints the block and shows its menu over it.
    func select() {
        backgroundColor = tintColor.withAlphaComponent(0.2)
        UISelectionFeedbackGenerator().selectionChanged()
        menu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: bounds.midX, y: bounds.minY)))
    }

    func copyText() { pasteboard.string = text }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        let text = text
        return UIMenu(children: [
            UIAction(title: PromptMenuText.copy) { [weak self] _ in self?.copyText() },
            UIAction(title: PromptMenuText.share) { _ in ChatShare.present(text) },
        ])
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration) -> CGRect {
        bounds
    }

    func editMenuInteraction(_ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
                             animator: any UIEditMenuInteractionAnimating) {
        animator.addCompletion { [weak self] in self?.backgroundColor = .clear }
    }
}

/// A prompt's rows in its answer's More menu: Edit and Resend (the newest prompt in the composer;
/// an earlier one in its own sheet, sent in a copy of the chat forked before it), then Bookmark and
/// Read Aloud. The native row's are `ChatNativeRowActions.promptRows`.
struct PromptMenuButtons: View {
    let turn: AgentTurn
    let isLast: Bool
    let context: ChatRowContext
    /// What the rows show, from the menu's snapshot (``reading()``, ``with(_:)``): the store's
    /// turns, which Edit and Resend and Bookmark are worked out from, change with every token.
    var facts = Facts()

    struct Facts: Equatable {
        /// An earlier prompt's Edit and Resend is offered (`ChatRowContext.canEditEarlier`).
        var editsEarlier = false
        var polish: ChatPolishMenuButtons.Facts?
    }

    /// Another agent's message has none (its card is not the person's prompt).
    var hasRows: Bool { turn.incoming == nil }

    private var polish: ChatPolishMenuButtons {
        ChatPolishMenuButtons(store: context.store, turnID: turn.id, prompt: turn.prompt)
    }

    /// The facts as the store has them now (in a snapshot's reader).
    func reading() -> Facts {
        guard hasRows else { return Facts() }
        return Facts(editsEarlier: !isLast && context.canEditEarlier(turnID: turn.id), polish: polish.reading())
    }

    func with(_ facts: Facts) -> Self {
        var copy = self
        copy.facts = facts
        return copy
    }

    var body: some View {
        #if DEBUG
        let _ = MenuBuildProbe.built("chat.prompt.menu")
        #endif
        if hasRows {
            let context = context
            let turnID = turn.id
            if isLast {
                Button("Edit and Resend", systemImage: "pencil") { context.editAndResend(turnID: turnID) }
            } else if facts.editsEarlier {
                Button("Edit and Resend", systemImage: "pencil") { context.editEarlier(turnID: turnID) }
            }
            polish.with(facts.polish)
        }
    }
}

/// Edit and Resend while the composer holds a draft: replace it only on a choice here, and
/// offer to copy it first.
@MainActor
enum ChatReplaceDraft {
    static func present(_ replace: @escaping (_ copyFirst: Bool) -> Void) {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        guard let top else { return }
        let sheet = UIAlertController(title: "Replace your draft?",
                                      message: "Edit and Resend puts this message in the composer.", preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Copy Draft and Replace", style: .default) { _ in replace(true) })
        sheet.addAction(UIAlertAction(title: "Replace Draft", style: .destructive) { _ in replace(false) })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
    }
}

/// The system share sheet for text, from the key window's top controller.
@MainActor
enum ChatShare {
    static func present(_ text: String) {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        guard let top else { return }
        let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = top.view
        top.present(sheet, animated: true)
    }
}
#endif
