import CmuxAgentQuestion
import CmuxConversationCore
import CmuxMobileArtifacts
import CmuxMobileModel
import CmuxMobileTransport
import CmuxStreamingVideo
import Foundation
import ImageIO
#if canImport(CmuxConversationUI)
import AVFoundation
import CmuxConversationUI
#endif

// The mock Chief is DEBUG and Demo only: never compiled into Production.
#if DEBUG
/// A local Chief for UI work and demos: a seeded history, read receipts,
/// a typing indicator while Chief "thinks", replies drawn from what was
/// asked, and tapbacks on messages that thank or praise it. The real Chief
/// is `ChiefDaemonBackend` (cmux-tui `conversation-*` over the link); both
/// sit behind `ConversationBackend`, so the screen does not change.
public final class ChiefMockBackend: ConversationFileBackend, ConversationVideoRangeBackend, ChiefLiveSource, ChiefFailureSource, @unchecked Sendable {
    public typealias Sleep = @Sendable (Duration) async -> Void
    let engine: Engine
    public let liveFeed = ChiefLiveFeed()
    /// Chief's failed replies: `-cmux-mobile-chief-fail-next-reply` fails the first one, as the
    /// Mac's brain posts a failed turn (ChiefFailedReplyTryAgainUITests).
    public let failureLog = ChiefFailureLog()
    /// The conversation every mock Chief opens: its session's id once it has opened, and the Mac
    /// Chief's row in New Message's demo (``MacHomeFeed/seedNewMessageRows(macID:macChief:moreChiefs:)``).
    public static let conversationID = "conv_chief_local"

    /// `sleep` paces Chief (pass a no-op in tests); `now` stamps messages.
    /// `quiet`: a new conversation with people (New Message's demo) — no seeded transcript,
    /// no question and no replies; a sent message is delivered and read.
    public init(identity: ChiefIdentity = .standard, now: Date = Date(),
                sleep: @escaping Sleep = { try? await Task.sleep(for: $0) }, quiet: Bool = false) {
        let showsLiveDemo = ProcessInfo.processInfo.arguments.contains("-cmux-mobile-chief-live")
        engine = Engine(identity: identity, now: now, sleep: sleep, showsLiveDemo: showsLiveDemo, quiet: quiet,
                        linkDrill: quiet ? nil : LinkDrill(arguments: ProcessInfo.processInfo.arguments),
                        failsNextReply: !quiet && ProcessInfo.processInfo.arguments.contains("-cmux-mobile-chief-fail-next-reply"),
                        failureLog: failureLog)
        self.sleep = sleep
        if !showsLiveDemo, !quiet {
            questionFeed.update([ChiefMockScript.question], seq: ChiefMockScript.questionSeq)
        }
        // Opt-in synthetic live state for before/after simulator captures.
        if showsLiveDemo {
            liveFeed.update(ChiefLive(key: "\(ChiefMockBackend.conversationID)\u{0}\(identity.chiefID)\u{0}demo-run", step: "demo-reply",
                text: String(repeating: "Checking the sample project and writing up the results.\n", count: 800)
                    + "The checks passed. The reply keeps its newest words in view.",
                activity: "Checking the sample project"))
        }
    }

    let sleep: Sleep

    /// The engine the mock Chief reports (``ChiefSession/aiProviders``): the harness a launch names
    /// (`-cmuxMobile.chief.mockHarness codex`), else Claude Code, Chief's default; `none`: no report,
    /// as before the phone read a Mac's engine. ChiefAIConsentProviderUITests films the question per engine.
    static var engineReport: ChiefEngineReport? {
        let harness = UserDefaults.standard.string(forKey: "cmuxMobile.chief.mockHarness") ?? "claude"
        guard harness != "none" else { return nil }
        return ChiefEngineReport(engine: .init(harness: harness))
    }

    /// The seeded transcript's last message asks to allow a command.
    public let questionFeed = ChiefQuestionFeed()

    public func events() -> AsyncStream<ConversationBackendEvent> {
        let (stream, continuation) = AsyncStream<ConversationBackendEvent>.makeStream(bufferingPolicy: .unbounded)
        Task { await engine.connect(continuation) }
        return stream
    }

    public func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        // `-cmux-mobile-chief-slow-history`: the newest page comes 5 s late, like a slow
        // link after a relaunch (ChiefKeptTranscriptUITests films the kept rows meanwhile).
        if beforeSeq == nil, ProcessInfo.processInfo.arguments.contains("-cmux-mobile-chief-slow-history") {
            await sleep(.seconds(5))
        }
        return await engine.history(beforeSeq: beforeSeq, limit: limit)
    }

    public func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage {
        try await engine.sendOverLink(draft)
    }

    public func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage {
        try await engine.react(messageID: messageID, reaction: reaction)
    }

    public func edit(messageID: String, text: String) async throws -> ConversationMessage {
        try await engine.update(messageID) { $0.text = text; $0.editedAt = Date(); $0.editCount += 1 }
    }

    public func unsend(messageID: String) async throws -> ConversationMessage {
        try await engine.update(messageID) { $0.text = ""; $0.unsentAt = Date(); $0.reactions = [] }
    }

    public func setTyping(_ isTyping: Bool) async {}

    public func markRead(upToSeq: Int) async {
        await engine.markRead(upToSeq)
    }

    /// Keeps the bytes in memory; the sent message carries them, so the
    /// bubble renders without a URL.
    public func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment {
        let size = ChiefImageSize(data: data)
        return await engine.upload(ConversationAttachment(
            id: "", kind: .image, width: size.width, height: size.height, url: nil, localData: data
        ))
    }

    public func uploadFileAttachment(_ data: Data, info: ConversationFileInfo) async throws -> ConversationAttachment {
        await engine.upload(ConversationAttachment(id: "", kind: .file, width: 0, height: 0, url: nil, localData: data, file: info))
    }

    /// Keeps the video with its poster and length, as the Mac's owner does.
    public func uploadVideoAttachment(_ data: Data, info: ConversationFileInfo, video: ConversationVideoInfo) async throws -> ConversationAttachment {
        await engine.upload(ConversationAttachment(id: "", kind: .video, width: video.width, height: video.height, url: nil,
                                                   localData: data, file: info, video: video))
    }

    /// The streaming demo's received videos (`-cmux-mobile-video-stream-demo`, ``ChiefMockScript/streamVideos``)
    /// read whole through the demo link: the path a small one, or any one before streaming, takes.
    public func videoData(for attachment: ConversationAttachment) async throws -> Data {
        #if os(iOS) && DEBUG
        guard let url = try await ChiefMockScript.streamVideoURL(attachment.id) else { throw ConversationVideoUnavailable() }
        let data = try Data(contentsOf: url)
        try await StreamingVideoDemo.wholeRead(byteCount: Int64(data.count))
        return data
        #else
        throw ConversationVideoUnavailable()
        #endif
    }

    /// The same videos in parts through the demo link (a streamed play).
    public func videoBytes(for attachment: ConversationAttachment, offset: Int64, length: Int) async throws -> ConversationVideoRange {
        #if os(iOS) && DEBUG
        guard let url = try await ChiefMockScript.streamVideoURL(attachment.id) else { throw ConversationVideoUnavailable() }
        let source = StreamingVideoDemo.ThrottledFileSource(url: url)
        return ConversationVideoRange(data: try await source.read(offset: offset, length: length), byteCount: source.byteCount)
        #else
        throw ConversationVideoUnavailable()
        #endif
    }

    public func close() {
        liveFeed.update(nil)
        Task { await engine.close() }
    }

    /// Hide Alerts and Send Read Receipts, kept for this run only.
    public func updateListState(_ change: ConversationListStateChange) async throws -> ConversationInfo {
        await engine.updateListState(change)
    }

    /// The link to the Mac dropping under the first send, then coming back (cmux-next-ios T23,
    /// Aziz on 5G: "sometimes Chief messages I send on iOS end up not delivered, then get sent a few
    /// seconds later or get sent on second attempt"). `-cmux-mobile-chief-link-drop lost` drops the
    /// message with the link; `landed` has the Mac take it while the answer is lost. The send fails as
    /// the dead link's does (`reply_timeout`), every send meanwhile finds the link `closed`, and after
    /// `-cmux-mobile-chief-link-back SECONDS` (8 by default) the link is back, `lagged`, as a new link's
    /// hello is. ChiefSendLinkDropUITests films it.
    struct LinkDrill: Sendable {
        enum Drop: String, Sendable { case lost, landed }
        var drop: Drop
        var back: Duration

        init?(arguments: [String]) {
            guard let flag = arguments.firstIndex(of: "-cmux-mobile-chief-link-drop"), flag + 1 < arguments.count,
                  let drop = Drop(rawValue: arguments[flag + 1]) else { return nil }
            self.drop = drop
            let seconds = arguments.firstIndex(of: "-cmux-mobile-chief-link-back")
                .flatMap { $0 + 1 < arguments.count ? Double(arguments[$0 + 1]) : nil } ?? 8
            back = .milliseconds(Int(seconds * 1000))
        }
    }

    actor Engine {
        let identity: ChiefIdentity
        let sleep: Sleep
        let conversationID = ChiefMockBackend.conversationID
        private var messages: [ConversationMessage] = []
        private var eventSeq = 0
        private var continuation: AsyncStream<ConversationBackendEvent>.Continuation?
        private var replyIndex = 0
        private var uploads: [String: ConversationAttachment] = [:]
        private var listState = ConversationListState(pinned: true, pinOrder: 0)

        func updateListState(_ change: ConversationListStateChange) -> ConversationInfo {
            listState = listState.applying(change)
            var info = identity.info(id: conversationID)
            info.listState = listState
            return info
        }

        /// No transcript and no replies (``ChiefMockBackend/init(identity:now:sleep:quiet:)``).
        let quiet: Bool

        /// Armed until the first send (``LinkDrill``).
        private var linkDrill: LinkDrill?
        /// The drill's link is down: sends find it closed.
        private var linkDown = false
        /// The next reply ends in a failed turn instead (``ChiefMockBackend/failureLog``).
        private var failsNextReply: Bool
        private let failureLog: ChiefFailureLog

        init(identity: ChiefIdentity, now: Date, sleep: @escaping Sleep, showsLiveDemo: Bool = false, quiet: Bool = false,
             linkDrill: LinkDrill? = nil, failsNextReply: Bool = false, failureLog: ChiefFailureLog = ChiefFailureLog()) {
            self.identity = identity
            self.failsNextReply = failsNextReply
            self.failureLog = failureLog
            self.sleep = sleep
            self.quiet = quiet
            self.linkDrill = linkDrill
            // A completed Chief reply would suppress the live bubble when the
            // first history page lands. This scene starts with an unanswered
            // synthetic prompt so both revisions show the long live reply.
            messages = showsLiveDemo ? [ConversationMessage(
                id: "demo-prompt", seq: 1, clientMessageID: "demo-prompt",
                senderID: identity.meID, sentAt: now, text: "Please check the sample project.",
                delivery: .read(nil)
            )] : quiet ? [] : ChiefMockScript.history(identity: identity, now: now)
        }

        private var headSeq: Int { messages.compactMap(\.seq).max() ?? 0 }

        func connect(_ continuation: AsyncStream<ConversationBackendEvent>.Continuation) {
            self.continuation = continuation
            continuation.yield(.connected(info: identity.info(id: conversationID), meID: identity.meID, lagged: false))
            continuation.yield(.readState(ConversationReadState(lastReadSeq: headSeq, unreadCount: 0, headSeq: headSeq)))
        }

        func close() {
            continuation?.finish()
            continuation = nil
        }

        /// Whether `-cmux-mobile-chief-mac-video` added its lines yet.
        private var addedMacVideo = false
        /// Whether `-cmux-mobile-video-stream-demo` added its videos yet.
        private var addedStreamVideos = false

        func history(beforeSeq: Int?, limit: Int) async -> ConversationHistoryPage {
            // `-cmux-mobile-chief-mac-video`: Chief sends a recording of the Mac's on a line of its own, through the
            // real wire (ChiefWire.message) with the recording read as the link reads it; with
            // `-cmux-mobile-chief-mac-video-before`, not read (a phone without the reader: a plain link).
            let arguments = ProcessInfo.processInfo.arguments
            if beforeSeq == nil, !addedMacVideo, arguments.contains("-cmux-mobile-chief-mac-video") {
                addedMacVideo = true
                messages += await ChiefMockScript.macVideo(identity: identity, after: headSeq,
                                                           reads: !arguments.contains("-cmux-mobile-chief-mac-video-before"))
            }
            #if os(iOS) && DEBUG
            if beforeSeq == nil, !addedStreamVideos, StreamingVideoDemo.isEnabled {
                addedStreamVideos = true
                messages += await ChiefMockScript.streamVideos(identity: identity, after: headSeq)
            }
            #endif
            let eligible = messages.filter { message in beforeSeq.map { (message.seq ?? 0) < $0 } ?? true }
            let page = Array(eligible.suffix(limit))
            return ConversationHistoryPage(messages: page, hasMore: eligible.count > page.count)
        }

        private func emit(_ message: ConversationMessage) {
            eventSeq += 1
            continuation?.yield(.message(message, eventSeq: eventSeq))
        }

        private func store(_ message: ConversationMessage) {
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                messages[index] = message
            } else {
                messages.append(message)
            }
        }

        func upload(_ attachment: ConversationAttachment) -> ConversationAttachment {
            let stored = ConversationAttachment(
                id: "att_local_\(uploads.count + 1)", kind: attachment.kind, width: attachment.width, height: attachment.height,
                url: nil, localData: attachment.localData, audio: attachment.audio, file: attachment.file, video: attachment.video
            )
            uploads[stored.id] = stored
            return stored
        }

        func send(_ draft: ConversationOutgoingDraft) -> ConversationMessage {
            if let existing = messages.first(where: { $0.clientMessageID == draft.clientMessageID }) { return existing }
            let message = take(draft)
            emit(message)
            Task { await self.respond(to: message) }
            return message
        }

        /// The message as Chief keeps it (its seq), with no event and no answer yet.
        private func take(_ draft: ConversationOutgoingDraft) -> ConversationMessage {
            let seq = headSeq + 1
            let message = ConversationMessage(
                id: "msg_local_\(seq)", seq: seq, clientMessageID: draft.clientMessageID, senderID: identity.meID,
                sentAt: Date(), text: draft.text, replyToID: draft.replyToID,
                attachments: draft.attachmentIDs.compactMap { uploads[$0] }, delivery: .delivered,
                mentions: draft.mentions, textRuns: draft.textRuns, effect: draft.effect
            )
            store(message)
            return message
        }

        /// ``send(_:)`` over the drill's link (``LinkDrill``): the first send drops it.
        func sendOverLink(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage {
            if linkDown { throw LinkError(code: "closed", message: "the link to the Mac closed") }
            guard let drill = linkDrill else { return send(draft) }
            linkDrill = nil
            linkDown = true
            continuation?.yield(.disconnected(reason: "The link to the Mac dropped"))
            let landed = drill.drop == .landed && !messages.contains { $0.clientMessageID == draft.clientMessageID }
                ? take(draft) : nil
            Task { await self.linkBack(after: drill.back, answering: landed) }
            // The dead link's answer never comes: its reply deadline ends the send (drill pace).
            await sleep(.milliseconds(1500))
            throw LinkError(code: "reply_timeout", message: "drill: the dropped link never sent its reply")
        }

        /// The drill's link is back, as a new link's hello: events were missed (`lagged`).
        private func linkBack(after delay: Duration, answering landed: ConversationMessage?) async {
            await sleep(delay)
            linkDown = false
            continuation?.yield(.connected(info: identity.info(id: conversationID), meID: identity.meID, lagged: true))
            continuation?.yield(.readState(ConversationReadState(lastReadSeq: headSeq, unreadCount: 0, headSeq: headSeq)))
            if let landed { await respond(to: landed) }
        }

        /// Read receipt, typing, then the reply (and a tapback when earned).
        func respond(to message: ConversationMessage) async {
            await sleep(.milliseconds(700))
            guard var read = messages.first(where: { $0.id == message.id }) else { return }
            read.delivery = .read(Date())
            store(read)
            emit(read)
            guard !quiet else { return }
            if let reaction = ChiefMockScript.tapback(for: message.text) {
                await sleep(.milliseconds(450))
                if var reacted = messages.first(where: { $0.id == message.id }) {
                    reacted.reactions.removeAll { $0.participantID == identity.chiefID }
                    reacted.reactions.append(ConversationReactionMark(participantID: identity.chiefID, reaction: reaction))
                    store(reacted)
                    emit(reacted)
                }
            }
            await sleep(.milliseconds(400))
            continuation?.yield(.typing(participantID: identity.chiefID, isTyping: true))
            let reply = !message.videoAttachments.isEmpty
                ? ChiefMockScript.videoReply(message.videoAttachments, photos: message.attachments.filter { $0.kind == .image }.count)
                : message.text.isEmpty && !message.attachments.isEmpty
                ? ChiefMockScript.photoReply(count: message.attachments.count)
                : ChiefMockScript.reply(to: message.text, index: replyIndex)
            replyIndex += 1
            // Typing time grows with the reply, as a person's would. `CMUX_MOBILE_CHIEF_TYPING_SECONDS`
            // holds it longer for a recording of the typing bubble (recording pace, not synchronization).
            let typing = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHIEF_TYPING_SECONDS"].flatMap(Double.init)
            await sleep(typing.map { .seconds($0) } ?? .milliseconds(min(2600, 900 + reply.count * 12)))
            let seq = headSeq + 1
            if failsNextReply {
                // The turn failed, as the brain posts it: the phone shows the plain sentence and keeps the detail.
                failsNextReply = false
                let failure = ChiefTurnFailure(kind: .other, reply: "", detail: "the agent stopped before it answered")
                failureLog.record(failure, messageID: "msg_local_\(seq)")
                let failed = ConversationMessage(id: "msg_local_\(seq)", seq: seq, clientMessageID: "chief-\(seq)",
                                                 senderID: identity.chiefID, sentAt: Date(), text: failure.displayText)
                store(failed)
                emit(failed)
                continuation?.yield(.typing(participantID: identity.chiefID, isTyping: false))
                return
            }
            // Markdown links and tables as the real Chief's arrive (``ChiefWire``).
            let linked = ConversationMarkdownLinks.extract(reply)
            let tabled = ConversationMarkdownTables.extract(linked.text, links: linked.links)
            let answer = ConversationMessage(
                id: "msg_local_\(seq)", seq: seq, clientMessageID: "chief-\(seq)", senderID: identity.chiefID,
                sentAt: Date(), text: tabled.text, textRuns: tabled.runs, links: tabled.links, tables: tabled.tables
            )
            store(answer)
            emit(answer)
            continuation?.yield(.typing(participantID: identity.chiefID, isTyping: false))
        }

        func react(messageID: String, reaction: ConversationReaction?) throws -> ConversationMessage {
            try update(messageID) { message in
                message.reactions.removeAll { $0.participantID == self.identity.meID }
                if let reaction {
                    message.reactions.append(ConversationReactionMark(participantID: self.identity.meID, reaction: reaction))
                }
            }
        }

        func update(_ messageID: String, _ change: (inout ConversationMessage) -> Void) throws -> ConversationMessage {
            guard var message = messages.first(where: { $0.id == messageID }) else {
                throw ConversationBackendError(code: 404, message: "unknown message")
            }
            change(&message)
            store(message)
            emit(message)
            return message
        }

        /// A message from Chief now (the mock's answer to an answered question).
        func post(_ text: String) {
            let seq = headSeq + 1
            let message = ConversationMessage(
                id: "msg_local_\(seq)", seq: seq, clientMessageID: "chief-\(seq)", senderID: identity.chiefID,
                sentAt: Date(), text: text
            )
            store(message)
            emit(message)
        }

        func markRead(_ seq: Int) {
            let head = headSeq
            let read = min(seq, head)
            let unread = messages.filter { ($0.seq ?? 0) > read && $0.senderID != identity.meID }.count
            continuation?.yield(.readState(ConversationReadState(lastReadSeq: read, unreadCount: unread, headSeq: head)))
        }
    }
}

/// The mock answers like the Mac: a pause where signing would be (mock
/// only: nothing is signed), then the question reads as answered and Chief
/// replies. Layout and flow only.
extension ChiefMockBackend: ChiefQuestionSource {
    public func recheckQuestions() async throws {}

    public func answer(_ question: AgentQuestion, with answer: AgentQuestionAnswer, signer: (any ChiefAnswerSigning)?,
                       approved: @escaping @Sendable () -> Void) async throws {
        await sleep(.milliseconds(1400))
        approved()
        await sleep(.milliseconds(600))
        questionFeed.update([AgentQuestion(id: question.id, source: question.source, items: question.items,
                                           state: .answered(answer))], seq: ChiefMockScript.questionSeq)
        let allowed = answer.selections.values.contains { $0.optionIDs.contains("allow") }
        await engine.post(allowed ? "Allowed. Claude is running cargo test -p cmux-mobile-link in cmux now."
                                  : "Told Claude not to run it. It will ask before trying another way.")
    }
}

/// The mock lists a few skills on `/`, as the Mac's Chief host does
/// (ChiefSlashSkills.swift); layout and flow only.
extension ChiefMockBackend: ChiefSlashSkillSource {
    public var slashSkills: [ChiefSlashSkill] {
        [
            ChiefSlashSkill(name: "cmux-views", description: "Build a cmux view page from what you describe.", source: "chief"),
            ChiefSlashSkill(name: "triage", description: "Sort the inbox and say what needs you.", source: "chief"),
            ChiefSlashSkill(name: "emil-prototype", description: "Explore several versions behind a live picker.", source: "claude"),
            ChiefSlashSkill(name: "verify-implementation", description: "Draft acceptance criteria, build, and verify with video.", source: "claude"),
            ChiefSlashSkill(name: "vercel:ai-sdk", description: "Answer questions about the AI SDK.", source: "plugin:vercel"),
        ]
    }
}

/// Chief's seeded transcript and canned replies.
struct ChiefMockScript {
    /// The question part of the seeded transcript's last message (seq 8).
    static let questionSeq = 8
    static let question = AgentQuestion(
        id: "msg_local_8#1",
        source: .init(harness: .chief, session: "chief", agentName: "Claude"),
        items: [.init(id: "allow", header: "Permission", prompt: "Allow Claude in cmux to run cargo test -p cmux-mobile-link?",
                      options: [.init(id: "allow", label: "Allow", detail: "Runs once, in the cmux workspace"),
                                .init(id: "deny", label: "Don't Allow")],
                      multiSelect: false, allowsOther: false)])

    static func history(identity: ChiefIdentity, now: Date) -> [ConversationMessage] {
        // `-cmux-mobile-chief-long-history`: 40 older lines first, so the transcript scrolls well
        // past a screen with the keyboard down (ChatBottomPinUITests reads it mid-history).
        let older: [(me: Bool, minutesAgo: Double, text: String)] = ProcessInfo.processInfo.arguments
            .contains("-cmux-mobile-chief-long-history") ? (0..<40).map { index -> (me: Bool, minutesAgo: Double, text: String) in
                let me = index % 3 == 1
                let text = me ? "Earlier note \(index + 1): what's next on the list?"
                    : "Earlier update \(index + 1): the build queue moved on and the checks for that branch are still running."
                return (me, Double(30 * 60 + (40 - index) * 7), text)
            } : []
        let lines: [(me: Bool, minutesAgo: Double, text: String)] = older + [
            (false, 26 * 60, "Morning. Overnight: Codex finished the docs page fix on cmux.com (**14 tests pass**), and the fleet build for feat-cmux-next-ios is **green**."),
            (true, 26 * 60 - 2, "nice. anything waiting on me?"),
            (false, 26 * 60 - 3, "One thing: Claude in cmux wants to know which transport to default to on cellular. It's waiting for your answer in that session."),
            (true, 95, "Can you start a Claude session on the cmux-next-ios workspace to build the workspaces tab?"),
            (false, 94, "Started Claude in cmux-next-ios on cmux mini 2 with your note as the first prompt. I'll tell you when it needs you."),
            (false, 41, "Claude finished the TabsKit integration. It opened 3 files and ran the build: **BUILD SUCCEEDED**."),
            (true, 40, "🙌 thanks"),
            (false, 3, "**Heads up:** Claude in cmux is asking to run `cargo test -p cmux-mobile-link`. Want me to allow it?"),
        ]
        // Each reply is later than the message it answers (the send-time
        // drawer shows every time).
        assert(zip(lines, lines.dropFirst()).allSatisfy { $0.minutesAgo > $1.minutesAgo })
        var messages: [ConversationMessage] = []
        for (index, line) in lines.enumerated() {
            let seq = index + 1
            // The seeded lines keep their ids and numbers with older lines before them.
            let number = seq - older.count
            // Setup's intro pictures keep the last few, which fit under the header.
            let first = DemoTour.current.map { 9 - $0.chiefMessages } ?? 1
            if number < first, DemoTour.current != nil { continue }
            let id = number > 0 ? "msg_local_\(number)" : "msg_local_older_\(seq)"
            // Chief's Markdown as the wire draws it (ChiefWire.message): bold runs, stars removed.
            let shown = line.me ? ChiefMarkdownBold.Rendered(text: line.text, runs: [], links: [], mentions: []) : ChiefMarkdownBold.render(line.text)
            var message = ConversationMessage(
                id: id, seq: seq, clientMessageID: "seed-\(seq)",
                senderID: line.me ? identity.meID : identity.chiefID,
                sentAt: now.addingTimeInterval(-line.minutesAgo * 60), text: shown.text,
                delivery: line.me ? .read(nil) : nil,
                textRuns: shown.runs
            )
            // Chief answers the request inline (an incoming reply quoting an outgoing message).
            if number == 5, first <= 4 { message.replyToID = "msg_local_4" }
            // And the user answers one of Chief's inline (an outgoing reply quoting Chief).
            if number == 7, first <= 6 { message.replyToID = "msg_local_6" }
            if number == 6 {
                message.reactions = [ConversationReactionMark(participantID: identity.meID, reaction: .heart)]
            }
            messages.append(message)
        }
        // `-cmux-mobile-chief-markdown-quote`: Chief's before/after table with its shots, a later line, and my reply to
        // the table, through the real wire (ChiefWire.message), so a capture shows the reply's quote of a Markdown
        // message (Lawrence, 2026-11-20: "this preview thing is not very good").
        if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-chief-markdown-quote") {
            messages += markdownQuote(identity: identity, now: now, after: messages.count)
        }
        // `-cmux-mobile-chief-shapes`: Aziz's I27 transcript shapes through the real wire: a photo I sent
        // (its bytes as the Cloud backend now downloads them; with `-cmux-mobile-chief-shapes-nobytes`, none,
        // as the old Cloud backend left every photo), my x.com link with a question, Chief's long answer,
        // its "Still can't answer" notes and a table, and my reply to one of them.
        if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-chief-shapes") {
            let bytes = ProcessInfo.processInfo.arguments.contains("-cmux-mobile-chief-shapes-nobytes") ? nil : shapesPhoto()
            messages += shapes(identity: identity, now: now, after: messages.count, photo: bytes)
        }
        return messages
    }

    static let shapesPhotoHash = String(repeating: "5a", count: 32)

    /// The `-cmux-mobile-chief-shapes` scene (I27): every message kind of Aziz's empty-bubble screenshot
    /// and swipe-to-reply recording, after the seeded `count`. Ids `msg_local_<count+1>`...
    static func shapes(identity: ChiefIdentity, now: Date, after count: Int, photo: Data?) -> [ConversationMessage] {
        let wire = ChiefWire(identity: identity)
        let photoPart: [String: Any] = [
            "type": "attachment", "hash": shapesPhotoHash, "name": "IMG_4210.png", "mime_type": "image/png",
            "byte_count": photo?.count ?? 812_000, "width": 1179, "height": 2556,
        ]
        // `replyTo`: -1 names a parent this phone never loaded (Chief threads a failed turn's
        // note under the message it answers); an offset names an earlier row of this scene.
        let parts: [(me: Bool, secondsAgo: Double, parts: [[String: Any]], replyTo: Int?, unsent: Bool)] = [
            (false, 600, [["type": "text", "text": "Status of the 3 fixes:\n- Group collapse: #73211 is open, unmerged.\n- Tab switch lag: its terminal is gone too, and there's no PR.\n- Archived row dim: #73230 is open and the agent is still running checks.\n\nReply `restart lag` to relaunch the tab-lag agent."]], nil, false),
            (true, 540, [photoPart], nil, false),
            (true, 530, [["type": "text", "text": "https://x.com/eastdakota/status/2128329678633287903 is this something we personally need to act on?"]], nil, false),
            (false, 520, [["type": "text", "text": "Still can't answer \u{201C}is this something we personally need to act on?\u{201D} (2 in a row). Install Claude Code from the Set Up card above, then send again."]], -1, false),
            (true, 400, [["type": "text", "text": "can i reserve mac minis for a day?"]], nil, false),
            (false, 390, [["type": "text", "text": "Still can't answer (7 in a row). Install Claude Code from the Set Up card above, then send again."]], 4, false),
            (false, 300, [["type": "text", "text": "Here are the minis:\n\n| Mini | Holder | Until |\n| --- | --- | --- |\n| cmux-7 | free | |\n| cmux-8 | Aziz | 18:00 |"]], nil, false),
            (true, 200, [["type": "text", "text": "never mind"]], nil, true),
        ]
        let formatter = ISO8601DateFormatter()
        let bytes = photo.map { [shapesPhotoHash: $0] } ?? [:]
        return parts.enumerated().compactMap { offset, line in
            let seq = count + offset + 1
            var object: [String: Any] = [
                "id": "msg_local_\(seq)", "seq": seq, "client_msg_id": "seed-\(seq)",
                "author": line.me ? identity.meID : identity.chiefID,
                "created_at": formatter.string(from: now.addingTimeInterval(-line.secondsAgo)),
                "parts": line.parts, "reactions": [],
            ]
            if let replyTo = line.replyTo {
                object["reply_to"] = ["message_id": replyTo < 0 ? "msg_not_loaded" : "msg_local_\(count + replyTo + 1)", "part_index": 0]
            }
            if line.unsent { object["retracted_at"] = formatter.string(from: now.addingTimeInterval(-line.secondsAgo + 30)) }
            return wire.message(object, peerReadSeq: line.me ? seq : 0, bytes: bytes)
        }
    }

    /// A phone-screenshot-shaped PNG (393 x 852 px, a gradient with bars), made here so the mock needs no asset.
    static func shapesPhoto() -> Data? {
        let width = 393, height = 852
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        for row in 0..<height {
            let t = CGFloat(row) / CGFloat(height)
            context.setFillColor(red: 0.12 + 0.2 * t, green: 0.18 + 0.1 * t, blue: 0.35 + 0.4 * t, alpha: 1)
            context.fill(CGRect(x: 0, y: row, width: width, height: 1))
        }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.85)
        for bar in 0..<6 {
            context.fill(CGRect(x: 32, y: 120 + bar * 90, width: bar % 2 == 0 ? 300 : 220, height: 28))
        }
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// The `-cmux-mobile-chief-markdown-quote` scene: three messages after the seeded `count`, the last my reply.
    static func markdownQuote(identity: ChiefIdentity, now: Date, after count: Int) -> [ConversationMessage] {
        let wire = ChiefWire(identity: identity)
        let table = """
            Both themes are fixed.

            | | Before | After |
            |---|---|---|
            | Light | ![before, light](/Users/me/shots/before-light.png) | ![after, light](/Users/me/shots/after-light.png) |
            | Dark | ![before, dark](/Users/me/shots/before-dark.png) | ![after, dark](/Users/me/shots/after-dark.png) |
            """
        let lines: [(me: Bool, secondsAgo: Double, text: String)] = [
            (false, 120, table),
            (false, 90, "See [PR 12](https://github.com/manaflow-ai/cmux/pull/12) ![the shot](/Users/me/shots/after-light.png) for the diff."),
            (true, 60, "this preview thing is not very good"),
        ]
        let formatter = ISO8601DateFormatter()
        return lines.enumerated().compactMap { offset, line in
            let seq = count + offset + 1
            var object: [String: Any] = [
                "id": "msg_local_\(seq)", "seq": seq, "client_msg_id": "seed-\(seq)",
                "author": line.me ? identity.meID : identity.chiefID,
                "created_at": formatter.string(from: now.addingTimeInterval(-line.secondsAgo)),
                "parts": [["type": "text", "text": line.text]], "reactions": [],
            ]
            if line.me { object["reply_to"] = ["message_id": "msg_local_\(count + 1)"] }
            return wire.message(object, peerReadSeq: line.me ? seq : 0)
        }
    }

    /// My ask and Chief's reply with its screen recording (``ChiefLocalVideo``), after seq `count`.
    static func macVideo(identity: ChiefIdentity, after count: Int, reads: Bool) async -> [ConversationMessage] {
        let wire = ChiefWire(identity: identity)
        let path = "/tmp/cmux-record/sidebar-fix.mp4"
        var movies: [String: ChiefMacMovie] = [:]
        #if os(iOS)
        if reads, StreamingVideoDemo.isEnabled, let url = try? await StreamingVideoDemoFiles.largeRecordingURL() {
            // The streaming runs: the 30 MB recording over the demo link, streamed when the policy streams it.
            let source = StreamingVideoDemo.ThrottledFileSource(url: url)
            if StreamingVideoPolicy.streams(byteCount: source.byteCount) {
                let stream = StreamingVideo.register(source, chunkBytes: 1 << 20)
                let head = (try? await source.read(offset: 0, length: 12)) ?? Data()
                movies[path] = await ChiefMacMovie.streamed(stream, byteCount: source.byteCount, head: head)
            } else if (try? await StreamingVideoDemo.wholeRead(byteCount: source.byteCount)) != nil {
                movies[path] = await ChiefMacMovie.read(url)
            }
        } else if reads, let url = try? await MockArtifactSource.recordingURL(), let movie = await ChiefMacMovie.read(url) {
            movies[path] = movie
        }
        #endif
        let now = Date()
        let lines: [(me: Bool, secondsAgo: Double, text: String)] = [
            (true, 50, "can you send me a recording of the sidebar fix?"),
            (false, 20, "Recorded it on the Mac:\n![the sidebar fix](\(path))"),
        ]
        let formatter = ISO8601DateFormatter()
        return lines.enumerated().compactMap { offset, line in
            let seq = count + offset + 1
            let object: [String: Any] = [
                "id": "msg_local_\(seq)", "seq": seq, "client_msg_id": "seed-\(seq)",
                "author": line.me ? identity.meID : identity.chiefID,
                "created_at": formatter.string(from: now.addingTimeInterval(-line.secondsAgo)),
                "parts": [["type": "text", "text": line.text]], "reactions": [],
            ]
            return wire.message(object, peerReadSeq: line.me ? seq : 0, movies: movies)
        }
    }

    #if os(iOS) && DEBUG
    /// The streaming demo's received videos, by attachment id: a 30 MB recording (it streams) and
    /// the 3 s clip (small: read whole, as before).
    static func streamVideoURL(_ id: String) async throws -> URL? {
        switch id {
        case "att:stream-demo-large": try await StreamingVideoDemoFiles.largeRecordingURL()
        case "att:stream-demo-small": try await MockArtifactSource.recordingURL()
        default: nil
        }
    }

    /// `-cmux-mobile-video-stream-demo`: Chief sends a large and a small video, held by the owner
    /// (no bytes on the phone, as a received video), each with its poster and length.
    static func streamVideos(identity: ChiefIdentity, after count: Int) async -> [ConversationMessage] {
        // Each run starts with no copy read whole by an earlier launch (the viewer plays a kept
        // copy from disk), so the before and after runs each take their own path.
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("ConversationAttachments", isDirectory: true)
        for id in ["att:stream-demo-large", "att:stream-demo-small"] {
            try? FileManager.default.removeItem(at: kept.appendingPathComponent(id.replacingOccurrences(of: ":", with: "_")))
        }
        var attachments: [ConversationAttachment] = []
        for (id, name) in [("att:stream-demo-large", "sidebar-walkthrough.mp4"), ("att:stream-demo-small", "button-press.mp4")] {
            guard let url = try? await streamVideoURL(id) else { continue }
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            #if canImport(CmuxConversationUI)
            let video = await ConversationVideoInfo.describe(AVURLAsset(url: url))
            #else
            let video = ConversationVideoInfo(durationMs: 0, width: 0, height: 0)
            #endif
            attachments.append(ConversationAttachment(
                id: id, kind: .video, width: video.width, height: video.height, url: nil,
                file: ConversationFileInfo(name: name, uti: "public.mpeg-4", byteCount: size), video: video
            ))
        }
        let now = Date()
        let ask = ConversationMessage(id: "msg_local_\(count + 1)", seq: count + 1, clientMessageID: "seed-\(count + 1)",
                                      senderID: identity.meID, sentAt: now.addingTimeInterval(-60),
                                      text: "send me both recordings", delivery: .read(nil))
        let answers = attachments.enumerated().map { index, attachment in
            ConversationMessage(id: "msg_local_\(count + 2 + index)", seq: count + 2 + index, clientMessageID: "seed-\(count + 2 + index)",
                                senderID: identity.chiefID, sentAt: now.addingTimeInterval(Double(index - 30)), text: "",
                                attachments: [attachment])
        }
        return [ask] + answers
    }
    #endif

    static func tapback(for text: String) -> ConversationReaction? {
        let lower = text.lowercased()
        if lower.contains("thank") || lower.contains("love") { return .heart }
        if lower.contains("great") || lower.contains("nice") || lower.contains("perfect") { return .thumbsup }
        if lower.contains("lol") || lower.contains("haha") { return .haha }
        return nil
    }

    static func photoReply(count: Int) -> String {
        count == 1
            ? "Got the photo. Want me to hand it to an agent, or keep it with this thread?"
            : "Got the \(count) photos. Want me to hand them to an agent, or keep them with this thread?"
    }

    /// The demo Chief's answer to videos: what it received of each (name, length, size, poster), so
    /// a run shows the video arrived whole, as the real Chief reads one from the Mac's owner.
    static func videoReply(_ videos: [ConversationAttachment], photos: Int) -> String {
        let lines = videos.map { video -> String in
            let info = video.video
            let name = video.file?.name ?? "video"
            let size = video.file.map { ByteCountFormatter.string(fromByteCount: $0.byteCount, countStyle: .file) } ?? ""
            let frame = (info?.width ?? 0) > 0 ? ", \(info?.width ?? 0)×\(info?.height ?? 0)" : ""
            let poster = info?.poster == nil ? "" : ", poster frame included"
            return "\(name): \(info?.clock ?? "0:00")\(frame), \(size)\(poster)"
        }
        let head = videos.count == 1 ? "Got the video" : "Got the \(videos.count) videos"
        let extra = photos == 0 ? "" : photos == 1 ? " and the photo" : " and the \(photos) photos"
        return "\(head)\(extra).\n" + lines.joined(separator: "\n")
    }

    static func reply(to text: String, index: Int) -> String {
        let lower = text.lowercased()
        if lower.contains("allow") || lower.contains("yes") || lower.contains("go ahead") {
            return "Done. I allowed `cargo test -p cmux-mobile-link` once; 42 tests passed in 6.1s. Claude is moving on to the dialers."
        }
        if lower.contains("status") || lower.contains("what's") || lower.contains("whats") || lower.contains("update") {
            return "3 workspaces are active. cmux: Claude is waiting on you (1 permission). cmux.com: Codex is working on the pricing page. fleet: idle for 2h."
        }
        if lower.contains("test") {
            return "Running the tests in cmux on Aziz's Mac Studio now. I'll post the result here."
        }
        if lower.contains("table") {
            return """
            Here are your agents:

            | Agent | Task | State |
            | --- | --- | :---: |
            | a42 | Keyboard | building |
            | a49 | Panes | done |
            | a52 | Pin tab | open |
            """
        }
        if lower.contains("stop") || lower.contains("cancel") {
            return "Stopped. Nothing else is running."
        }
        let fallbacks = [
            "On it. I'll start that in the right workspace and report back here.",
            "Got it. Want me to do that on Aziz's Mac Studio or on cmux mini 2?",
            "Sure. I'll keep an eye on it and ping you only if an agent needs a decision.",
        ]
        return fallbacks[index % fallbacks.count]
    }
}
#endif

/// Pixel size of encoded image bytes (JPEG, PNG, HEIC), read from the header.
struct ChiefImageSize {
    var width = 0
    var height = 0

    init(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return }
        var width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        // EXIF orientations 5-8 are rotated a quarter turn.
        if let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue, orientation >= 5 {
            swap(&width, &height)
        }
        self.width = width
        self.height = height
    }
}
