import CmuxAgentQuestion
import CmuxConversationCore
import CmuxDomain
import CmuxMobileChief
import Foundation
import Observation

/// What the person does in a Chief conversation, over the old session: sends, attachments,
/// tapbacks, edits and take-backs go to the session's backend (`ConversationBackend`), the read
/// marker and this phone's settings to its `ConversationStore`, answers to `ChiefSession.answer`,
/// Stop to the Mac Chief's `ChiefControl`, and the Cloud hand-off to `ChiefSources.askCloudChief`.
extension LiveConversation {
    /// The session, when it has a connection to write to; else why not, under `title`.
    private func reachable(_ title: String) throws(UserFacingError) -> ChiefSession {
        start()
        guard let session, !(session.backend is ChiefOfflineBackend) else {
            let words: String
            switch availability {
            case let .unavailable(reason, _, _): words = reason
            case .connecting: words = "Chief is still connecting. Try again in a moment."
            case .ready, .macAway: words = "Try again."
            }
            throw UserFacingError(title: title, message: words)
        }
        return session
    }

    func send(_ message: ChiefOutgoingMessage) async throws(UserFacingError) -> ChiefMessage {
        // The same send twice stores one message: the second gets the first one's answer, and the
        // Chief's side also stores a client id once.
        if let stored = sent[message.clientID] { return stored }
        if let running = sending[message.clientID] { return try await running.value.get() }
        let backend = try reachable("Not Delivered").backend
        let draft = ConversationOutgoingDraft(
            clientMessageID: message.clientID, text: message.text, replyToID: message.replyToID,
            attachmentIDs: message.attachmentIDs)
        let task = Task { [weak self] () -> Result<ChiefMessage, UserFacingError> in
            let failure = UserFacingError(title: "Not Delivered", message: "The message didn't reach Chief. Try again.")
            do {
                let stored = try await backend.send(draft)
                guard let self else { return .failure(failure) }
                return .success(self.map(stored))
            } catch {
                return .failure(failure)
            }
        }
        sending[message.clientID] = task
        let result = await task.value
        sending[message.clientID] = nil
        if case let .success(stored) = result {
            if sent.count >= 64 { sent.removeAll() }
            sent[message.clientID] = stored
        }
        return try result.get()
    }

    func upload(_ data: Data, name: String, mimeType: String) async throws(UserFacingError) -> ChiefAttachment {
        let backend = try reachable("Couldn't attach \(name)").backend
        let isImage = mimeType.hasPrefix("image/")
        // Pictures go to every Chief; other files only to one whose backend takes them.
        guard isImage || backend is any ConversationFileBackend else {
            throw UserFacingError.notAvailableYet("Sending files to this Chief")
        }
        do {
            let stored: ConversationAttachment
            if isImage {
                stored = try await backend.uploadImage(data, mimeType: mimeType)
            } else {
                stored = try await backend.uploadFile(data, info: ConversationFileInfo(name: name, mimeType: mimeType, byteCount: Int64(data.count)))
            }
            var attachment = ConversationMapping.attachment(stored)
            if stored.file == nil {
                attachment.name = name
                attachment.mimeType = mimeType
                attachment.byteCount = Int64(data.count)
            }
            return attachment
        } catch {
            throw UserFacingError(title: "Couldn't attach \(name)", message: "Try again.")
        }
    }

    func react(to messageID: ChiefMessage.ID, with tapback: String?) async throws(UserFacingError) -> ChiefMessage {
        let backend = try reachable("Couldn't react").backend
        var reaction: ConversationReaction?
        if let tapback {
            guard let known = ConversationReaction(rawValue: tapback) else {
                throw UserFacingError(title: "That reaction can't be used here", isRetryable: false)
            }
            reaction = known
        }
        do {
            return map(try await backend.react(messageID: messageID, reaction: reaction))
        } catch {
            throw UserFacingError(title: "Couldn't react", message: "Try again.")
        }
    }

    func edit(_ messageID: ChiefMessage.ID, text: String) async throws(UserFacingError) -> ChiefMessage {
        let backend = try reachable("Couldn't edit the message").backend
        do {
            return map(try await backend.edit(messageID: messageID, text: text))
        } catch {
            throw UserFacingError(title: "Couldn't edit the message", message: "Try again.")
        }
    }

    func retract(_ messageID: ChiefMessage.ID) async throws(UserFacingError) -> ChiefMessage {
        let backend = try reachable("Couldn't unsend the message").backend
        do {
            return map(try await backend.unsend(messageID: messageID))
        } catch {
            throw UserFacingError(title: "Couldn't unsend the message", message: "Try again.")
        }
    }

    func setTyping(_ isTyping: Bool) async {
        guard let backend = session?.backend, !(backend is ChiefOfflineBackend) else { return }
        await backend.setTyping(isTyping)
    }

    func markRead(through seq: Int) async {
        start()
        guard let session else { return }
        // The store moves the marker and tells the Chief's side (with Read Receipts on).
        session.store.markRead(through: seq)
        session.markSeen()
        // Read through the newest message: the Mac's list drops its unread count and mark too.
        let head = session.store.messages.last { $0.seq != nil }?.seq ?? 0
        if let macConversation, seq >= head { home.markRead(macConversation) }
    }

    func answer(_ questionID: ChiefQuestion.ID, options: [ChiefQuestion.Option.ID], text: String?) async throws(UserFacingError) {
        let session = try reachable("Answer not sent")
        guard session.backend is any ChiefQuestionSource,
              let question = session.questions.first(where: { $0.id == questionID }), let item = question.items.first else {
            throw UserFacingError(title: "That question is gone", isRetryable: false)
        }
        if !question.isPending, session.answers[questionID]?.state != .unconfirmed { return }
        if session.answers[questionID]?.state == .unconfirmed {
            // An answer whose reply was lost: ask the Mac whether it has it.
            session.checkAnswer(questionID)
        } else {
            let written = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            session.answer(question, with: AgentQuestionAnswer(selections: [
                item.id: AgentQuestionAnswer.Selection(optionIDs: options, other: written?.isEmpty == false ? written : nil),
            ]))
        }
        // The old flow signs the answer with this iPhone's approval key, sends it, and says where
        // it is; the Mac counts it only once stored.
        _ = await waitUntil(timeout: .seconds(60)) { !(session.answers[questionID]?.isBusy ?? false) }
        switch session.answers[questionID]?.state {
        case .sent?:
            return
        case let .failed(words)?:
            throw UserFacingError(title: "Answer not sent", message: words)
        case .unconfirmed?:
            throw UserFacingError(title: "Couldn't confirm the answer", message: "Chief may have it. Try again to check.")
        default:
            throw UserFacingError(title: "Answer not sent", message: "Try again.")
        }
    }

    func stop() async throws(UserFacingError) -> Bool {
        let session = try reachable("Couldn't stop Chief")
        // Only the Mac's Chief has a Stop in the old layer (`chief.stop` over the Mac link).
        guard let control = session.control else { throw UserFacingError.notAvailableYet("Stopping this Chief") }
        do {
            return try await control.stop()
        } catch {
            throw UserFacingError(title: "Couldn't stop Chief", message: "Try again.")
        }
    }

    func retryConnecting() {
        start()
        guard let session else { return resolve(force: true) }
        if session.canRetryConnecting {
            session.retryConnecting()
        } else if cloudID != nil {
            // Looks for the account's Cloud Chiefs again; does nothing while a look runs.
            sources.recheck()
        } else {
            resolve(force: true)
        }
    }

    func askCloudChief(_ text: String) async throws(UserFacingError) {
        start()
        // The old hand-off takes its context from the Mac's own Chief only.
        guard let session, session === sources.mac else {
            throw UserFacingError.notAvailableYet("Asking your Cloud Chief from this Chief")
        }
        guard sources.cloudChief != nil else {
            throw UserFacingError(title: "No Cloud Chief to ask", message: "Start a Chief in cmux Cloud first.", isRetryable: false)
        }
        await sources.askCloudChief(text)
    }

    func setMuted(_ muted: Bool) async throws(UserFacingError) {
        let session = try reachable(muted ? "Couldn't hide alerts" : "Couldn't show alerts")
        guard session.isMuted != muted else { return }
        let refusal = ListStateRefusal()
        session.setMuted(muted) { refusal.refused = true }
        let saved = await waitUntil(timeout: .seconds(8)) { refusal.refused || session.isMuted == muted }
        guard saved, !refusal.refused else {
            throw UserFacingError(title: muted ? "Couldn't hide alerts" : "Couldn't show alerts", message: "Try again.")
        }
        home.refresh()
    }

    func setSendsReadReceipts(_ on: Bool) async throws(UserFacingError) {
        let session = try reachable("Couldn't change Read Receipts")
        guard session.sendsReadReceipts != on else { return }
        let refusal = ListStateRefusal()
        session.setSendsReadReceipts(on) { refusal.refused = true }
        let saved = await waitUntil(timeout: .seconds(8)) { refusal.refused || session.sendsReadReceipts == on }
        guard saved, !refusal.refused else {
            throw UserFacingError(title: "Couldn't change Read Receipts", message: "Try again.")
        }
    }
}

/// Whether the old store refused a setting (it reports a refusal, never a success).
@MainActor
@Observable
private final class ListStateRefusal {
    var refused = false
}
