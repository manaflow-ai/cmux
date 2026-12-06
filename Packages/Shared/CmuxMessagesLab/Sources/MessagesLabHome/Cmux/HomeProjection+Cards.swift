import AppKit
import CmuxHomeCore
import OSLog

/// The chat cards' live state and clicks (HomeCardRowProvider): the mapping stores each card's body; this pass
/// fills what this Mac knows now (a machine's answer, a page's thumbnail, a question's state in the chat) and
/// redraws a card only when that changed.
extension HomeProjection {
    /// A card's key: its message and its body (a message may hold several cards).
    static func cardKey(_ message: ID, _ payload: HomeCardPayload) -> String {
        message + "#" + String(HomeDiagramRowProvider.version(payload.body))
    }

    /// Redraws each shown card whose live state changed. At most one question is open: the newest, until the
    /// person writes after it (``ChatCardQuestionState``).
    func refreshCards() {
        guard !stopped, let store = controller.store else { return }
        struct Found { var message: ID; var index: Int; var part: CustomPart; var payload: HomeCardPayload; var position: Int }
        var found: [Found] = []
        var chat: [(fromPerson: Bool, text: String, questions: [ChatCardQuestion])] = []
        for message in store.state.conversation.messages where message.deletedAt == nil && message.retractedAt == nil {
            var questions: [ChatCardQuestion] = []
            var text = ""
            for (index, part) in message.parts.enumerated() {
                switch part {
                case .custom(let custom) where custom.kind == HomeCardRowProvider.kind:
                    guard let payload = HomeCardRowProvider.payload(custom) else { continue }
                    found.append(Found(message: message.id, index: index, part: custom, payload: payload, position: chat.count))
                    if case .question(let question)? = payload.card { questions.append(question) }
                case .text(let words, _):
                    text += text.isEmpty ? words : "\n" + words
                default:
                    break
                }
            }
            chat.append((message.senderId == me.rawValue, text, questions))
        }
        guard !found.isEmpty else { return }
        let states = ChatCardQuestionState.states(chat)
        for card in found {
            let key = Self.cardKey(card.message, card.payload)
            var live = cards.live(card.payload, card: key)
            if case .question(let question)? = card.payload.card {
                let state = states[.init(message: card.position, id: question.id)] ?? .open
                if let choice = cards.sendingChoice(key), state == .open {
                    live.question = .sending(choice: choice)
                } else {
                    if state != .open { cards.sent(key) }
                    live.question = switch state {
                    case .open: .open
                    case .answered(let choice): .answered(choice: choice)
                    case .replaced: .replaced
                    }
                }
            }
            guard live != card.payload.live else { continue }
            var payload = card.payload
            payload.live = live
            guard let part = HomeCardRowProvider.custom(payload), part != card.part else { continue }
            controller.dispatch(.setCustomPart(card.message, card.index, part))
        }
    }

    /// A click on a card's button or thumbnail.
    func cardAction(_ ref: PartRef, _ action: HomeCardLayout.Action) {
        guard !stopped, let store = controller.store, let message = store.state.message(ref.messageId),
              case .custom(let custom)? = message.parts[checked: ref.partIndex],
              let payload = HomeCardRowProvider.payload(custom), let card = payload.card else { return }
        let key = Self.cardKey(message.id, payload)
        switch (action, card) {
        case (.openScreen, .screen(let screen)):
            let reach = cards.reach
            // task-owner: one click; ends when the alias is read (ssh -G only reads the config)
            Task { @MainActor in
                let host = await reach.host(machine: screen.machine, address: screen.address)
                guard let url = URL(string: "vnc://" + host) else { return }
                Self.cardLog.notice("chat card opens Screen Sharing to \(screen.machine, privacy: .public)")
                NSWorkspace.shared.open(url)
            }
            if payload.live.online == false { cards.recheck(screen) }
        case (.openPage, .preview(let page)):
            // Beside the chat, never the focused pane (the host's link routing), as any link in Home opens.
            controller.onOpenLink(page.url, false)
        case (.thumbnail, .preview(let page)):
            cards.thumbnailClicked(page, key: key)
        case (.answer(let index), .question(let question)):
            guard payload.live.question == .open, let option = question.options[checked: index] else { return }
            answer(option, key: key)
        default:
            break
        }
    }

    /// Sends `option`'s reply as the person's message: the asker reads it as any reply.
    private func answer(_ option: ChatCardQuestion.Option, key: String) {
        cards.send(key, label: option.label)
        refreshCards()
        let homeStore = self.homeStore, conversation = self.conversation
        // task-owner: one answer; ends with the owner's answer
        Task { @MainActor [weak self] in
            do {
                _ = try await homeStore.perform(.sendMessage(conversation: conversation, parts: [.text(option.reply)]), key: .make())
            } catch {
                Self.cardLog.error("chat card answer refused: \(String(describing: error), privacy: .public)")
                self?.cards.sent(key)
                self?.refreshCards()
            }
        }
    }

    static let cardLog = Logger(subsystem: "com.cmuxterm.app.next", category: "home.cards")
}
