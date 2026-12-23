import CmuxConversationCore
import CmuxMobileAgentChat
import CmuxMobileTransport
import CryptoKit
import Foundation
import os

/// The real Chief: the Mac's Chief conversation owner (the cmux-tui session
/// of the Chief home that every cmux-next build on the Mac shares), reached
/// through the link's `chief` channel, which cmux-mobile-host scopes to the owner's
/// conversations with agents (verify/relay-security.md, "Chief"). Finds the
/// conversation the Mac's Home shows (the oldest one with `agent_mux`, as
/// `HomeChiefName.select`), subscribes, loads pages with
/// `conversation-snapshot` / `conversation-history`, writes with
/// `conversation-op`, and turns `conversation-changed` / `conversation-typing`
/// events into store events. A `rev` gap means events were missed: the store
/// is told to refetch. The phone never creates Chief: the Mac does, with its
/// own idempotent request, when Home opens.
public final class ChiefDaemonBackend: ConversationFileBackend, ConversationVideoRangeBackend, ChiefFailureSource, @unchecked Sendable {
    let core: Core
    /// The conversation this backend was opened on, when named (a Mac Home row's): a session swapping
    /// to it keeps its store when it shows that conversation already (``ChiefSession/use(_:identity:)``).
    public let openedConversationID: String?

    /// `movies`: reads the Mac's recordings a message names on lines of their own (``ChiefLocalVideo``); nil: they stay links.
    /// `keptScope`: the account and the Mac whose attachment bytes this phone keeps on disk for the
    /// next launch (``ChiefAttachmentBytes``); nil: they are kept for this run only.
    public init(client: DaemonClient, identity: ChiefIdentity = .standard, conversationID: String? = nil,
                preferences: ChiefPreferences = ChiefPreferences(), movies: ChiefMacMovies? = nil,
                keptBytes: ChiefAttachmentBytes = .shared, keptScope: String? = nil, bytesChannel: BytesChannel? = nil,
                shown: ChiefShownChannel? = nil) {
        openedConversationID = conversationID
        core = Core(client: client, identity: identity, conversationID: conversationID, preferences: preferences, movies: movies,
                    keptBytes: keptBytes, keptScope: keptScope, bytesChannel: bytesChannel, shownChannel: shown)
        control = ChiefControl(client: client)
    }

    /// The conversation is on screen or left it (``ChiefSession/isVisible``): with a
    /// ``ChiefShownChannel`` its events and sends also go on the link's chat lane meanwhile.
    public func setOnScreen(_ on: Bool) {
        core.onScreen.withLock { $0 = on }
        // The newest word wins whatever order these run in.
        Task { [core] in await core.settleShown() }
    }

    /// Reads the Mac's recordings a message names on lines of their own over `movies` from now on
    /// (``ChiefSession`` passes its Mac file reader); nil: they stay links.
    public func useMovies(_ movies: ChiefMacMovies?) {
        core.movieSource.set(movies)
    }

    /// The brain's engine controls (model, harness, effort, stop) on the same channel.
    public let control: ChiefControl

    /// The Mac's avatar event (cmux-tui events.md `chief-profile-changed`).
    static let profileEvent = "chief-profile-changed"

    /// Draws Chief with the Mac's avatar text (nil: "C"), as an engine
    /// report or a `chief-profile-changed` event gives it.
    public func applyAvatar(_ text: String?) async {
        await core.applyAvatar(text)
    }

    /// Chief's failed turns with the brain's raw error, by message id.
    public var failureLog: ChiefFailureLog { core.failureLog }

    /// The newest page a connection reads with its first snapshot: the phone store's page
    /// (`ConversationStore.defaultPageSize`, a main-actor value this one must equal: a test holds
    /// them together). The history sync pages by it too, so after a reconnect with fewer new
    /// messages than this it reads nothing more.
    public static let newestPageSize = 50

    /// The link service of the Chief owner (cmux-mobile-host `chief`).
    public static let service = "chief"

    /// The conversation a Mac's `conversation-list` shows as Chief (the oldest with Chief and me in
    /// it), nil when the Mac has not started Chief.
    public static func chiefConversation(in conversations: [[String: Any]], identity: ChiefIdentity = .standard) -> String? {
        ChiefWire(identity: identity).chiefConversation(in: conversations)
    }

    /// What every `chief` channel is opened with: the Mac sends its large lines (a page of
    /// messages, a chunk of a photo) compressed (cmux-mobile-host `link_deflate.rs`). An older Mac
    /// ignores it and sends text, which reads the same.
    public static let channelArgs = ["compression": "deflate"]

    /// Opens a second `chief` channel for attachment bytes (photo reads and uploads). With one, a
    /// send, a reply and typing never wait behind a photo's pieces on `client`'s channel (verified
    /// against a Mac, 2026-12-11). The owner keeps attachments by hash per conversation, so an
    /// upload on one connection is named by a message sent on another.
    public typealias BytesChannel = @Sendable () async throws -> DaemonClient

    /// A bytes channel on `link`: on the lane for large bodies
    /// (``BodyRouting``), like a terminal composer's upload and a file preview, so a picture is
    /// last in the tunnel's order (keys, the tab on screen, the list, the other chats, then
    /// media). On the main stream it ranked with the other chats and the list's deltas (pair run
    /// V9: Chief's picture on Bulk in both arms). A Mac without the lane: the main
    /// stream, as before.
    public static func bytesChannel(on link: any MacLink) -> BytesChannel {
        { client(on: try await BodyRouting.open(on: link, service: service, args: channelArgs)) }
    }

    /// The client of a channel opened with ``channelArgs``.
    public static func client(on channel: any LinkChannel) -> DaemonClient {
        DaemonClient(channel: channel, compressed: true)
    }

    /// Opens the `chief` channel on `link`.
    public static func open(link: any MacLink, identity: ChiefIdentity = .standard) async throws -> ChiefDaemonBackend {
        let channel = try await link.openChannel(service: service, args: channelArgs)
        return ChiefDaemonBackend(client: client(on: channel), identity: identity, shown: .on(link))
    }

    /// Answers the question part `partIndex` of `messageID` (`question.answer`).
    /// The Mac counts it only with this iPhone's signed approval
    /// (cmux-mobile-host `chief_answers.rs`): `signer` signs this
    /// exact answer for this Mac, conversation and question.
    public func answerQuestion(messageID: String, partIndex: Int, answer: JSONValue,
                               signer: any ChiefAnswerSigning) async throws -> ConversationMessage {
        try await core.answer(messageID: messageID, partIndex: partIndex, answer: answer, signer: signer)
    }

    /// Renames the conversation (`title.set`), as the Mac's Chief settings do.
    public func rename(_ title: String) async throws {
        _ = try await core.op(["kind": "title.set", "title": title], expectMessage: false)
    }

    /// Hide Alerts and Send Read Receipts belong to this phone
    /// (``ChiefPreferences``); other list actions do not apply to Chief.
    public func updateListState(_ change: ConversationListStateChange) async throws -> ConversationInfo {
        try await core.updateListState(change)
    }

    public func events() -> AsyncStream<ConversationBackendEvent> {
        let (stream, continuation) = AsyncStream<ConversationBackendEvent>.makeStream(bufferingPolicy: .unbounded)
        Task { await core.run(continuation) }
        return stream
    }

    public func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        try await core.history(beforeSeq: beforeSeq, limit: limit)
    }

    /// A page for the phone's kept history (``ChiefSession/syncHistory()``): its messages without
    /// their attachments' bytes, which the history never keeps, so reading it downloads none.
    public func historyForKeeping(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        guard let beforeSeq else { return try await core.newestPage(limit: limit, readsAttachments: false) }
        return try await core.history(beforeSeq: beforeSeq, limit: limit, readsAttachments: false)
    }

    /// The newest page right after `.connected`: the one the connection read (see `Core.newestPage`).
    public func newestPage(limit: Int) async throws -> ConversationHistoryPage {
        try await core.newestPage(limit: limit)
    }

    public func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage {
        try await core.send(draft)
    }

    public func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage {
        try await core.react(messageID: messageID, reaction: reaction)
    }

    public func edit(messageID: String, text: String, textRuns: [ConversationTextRun]) async throws -> ConversationMessage {
        try await edit(messageID: messageID, text: text)
    }

    public func edit(messageID: String, text: String) async throws -> ConversationMessage {
        try await core.op(["kind": "message.edit", "message_id": messageID, "parts": [["type": "text", "text": text]]])
    }

    public func unsend(messageID: String) async throws -> ConversationMessage {
        try await core.op(["kind": "message.retract", "message_id": messageID])
    }

    public func setTyping(_ isTyping: Bool) async {
        await core.typing(isTyping)
    }

    public func markRead(upToSeq: Int) async {
        await core.markRead(upToSeq)
    }

    /// `conversation-attachment-upload` (capability `local-attachments-v1`):
    /// begin by SHA-256, send 2 MiB chunks, commit. The message names the
    /// stored hash in an `attachment` part.
    public func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment {
        let size = ChiefImageSize(data: data)
        let ext = mimeType == "image/png" ? "png" : mimeType == "image/heic" ? "heic" : "jpg"
        return try await core.upload(data, mimeType: mimeType, name: "IMG_\(Int(Date().timeIntervalSince1970)).\(ext)",
                                     width: size.width, height: size.height, file: nil)
    }

    public func uploadFileAttachment(_ data: Data, info: ConversationFileInfo) async throws -> ConversationAttachment {
        try await core.upload(data, mimeType: info.mimeType, name: info.name, width: nil, height: nil, file: info)
    }

    /// A video goes as the Mac's Home sends one: its bytes, its length and display size, and its
    /// poster as the owner's derived image (the begin declares it, `needs` asks for its piece).
    public func uploadVideoAttachment(_ data: Data, info: ConversationFileInfo, video: ConversationVideoInfo) async throws -> ConversationAttachment {
        try await core.upload(data, mimeType: info.mimeType, name: info.name, width: video.width, height: video.height,
                              file: info, video: video)
    }

    /// A video's bytes, read from the owner when it is played: a message carries its poster only.
    public func videoData(for attachment: ConversationAttachment) async throws -> Data {
        guard attachment.id.hasPrefix("att:") else { throw ConversationVideoUnavailable() }
        // In the chunks a photo is read in: a 2 MiB chunk is 2.7 MB on one line, which a slow link
        // carries for 17 s or more with every other answer of the channel waiting behind it.
        guard let data = await core.read(hash: String(attachment.id.dropFirst(4)), variant: "original", chunk: Core.readChunkBytes) else {
            throw ConversationBackendError(code: -4, message: "the video could not be read")
        }
        return data
    }

    /// Part of a video's bytes (a streamed play, ``ConversationVideoRangeBackend``): the owner's
    /// `conversation-attachment-read` from `offset`, in the chunks a whole read uses so a send's
    /// answer never waits behind a large one.
    public func videoBytes(for attachment: ConversationAttachment, offset: Int64, length: Int) async throws -> ConversationVideoRange {
        guard attachment.id.hasPrefix("att:") else { throw ConversationVideoUnavailable() }
        return try await core.readRange(hash: String(attachment.id.dropFirst(4)), offset: offset, length: length)
    }

    public func close() {
        Task { await core.close() }
    }

    /// What the phone says when the Mac has no Chief conversation yet.
    public static let notStarted = String(localized: "Chief hasn't started on this Mac yet. Open Home in cmux on the Mac to start it.")

    actor Core {
        let client: DaemonClient
        /// Chief's avatar follows the Mac (`chief-profile-changed`).
        private(set) var identity: ChiefIdentity
        private(set) var wire: ChiefWire
        let preferences: ChiefPreferences
        private var conversationID: String?
        private var info: ConversationInfo?
        /// Chief's questions in this conversation (``ChiefQuestionFeed``).
        nonisolated let questionFeed = ChiefQuestionFeed()
        /// Failed turns by message id, with the brain's raw error (``ChiefFailureLog``).
        nonisolated let failureLog = ChiefFailureLog()
        private var continuation: AsyncStream<ConversationBackendEvent>.Continuation?
        private var rev: UInt64 = 0
        private var eventSeq = 0
        private var peerReadSeq = 0
        private var lastSeq = 0
        /// Messages seen, by id: my current tapback (to replace it) and receipts.
        private var known: [String: ConversationMessage] = [:]
        private var readTask: Task<Void, Never>?
        /// Uploaded attachments by the id the store holds, as message parts.
        private var uploadedParts: [String: [String: Any]] = [:]
        /// Attachment bytes by hash: uploaded here or read once with `conversation-attachment-read`.
        private var attachmentBytes: [String: Data] = [:]
        /// Bytes read on earlier connections of this run (``ChiefAttachmentBytes``): a reconnect reads none again.
        private let keptBytes: ChiefAttachmentBytes
        /// The account and Mac the bytes are kept on disk for; nil: not on disk.
        private let keptScope: String?
        /// 2 MiB: base64 keeps each line under the link's 4 MiB line cap.
        static let chunkBytes = 2 * 1024 * 1024
        /// What one read of a message's attachment asks for at a time. The owner answers a
        /// connection's lines in order, so a send's answer waits behind the chunk on its way:
        /// 256 KiB is about 2 s of a 1.25 Mbit link, where a 2 MiB chunk was 17 s.
        static let readChunkBytes = 256 * 1024
        /// The messages the connection's snapshot asks for: the store's first page, so opening
        /// Chief reads it once (``ChiefDaemonBackend/newestPageSize``).
        static let newestTail = ChiefDaemonBackend.newestPageSize
        /// The snapshot the connection read, while nothing changed since (`rev`): the newest page
        /// for whoever asks next (the store, the history sync) without another read.
        private var newest: (rev: UInt64, snapshot: [String: Any])?
        /// A connect on its way, and the newest-page reads waiting for its snapshot.
        private var connecting = false
        private var connectWaiters: [CheckedContinuation<Void, Never>] = []
        /// The channel open only while the conversation is on screen (``ChiefShownChannel``), and
        /// the order of the events the two channels bring; both nil: one channel, as before.
        private let shownChannel: ChiefShownChannel?
        private let order: (any ChiefEventOrdering)?
        private var shown: DaemonClient?
        /// Whether the conversation is on screen now, as its session last said.
        nonisolated let onScreen = OSAllocatedUnfairLock(initialState: false)
        #if DEBUG
        /// Tests: the messages this actor decoded, and how many of them on the main thread
        /// (none: a page of the Mac's costs the main thread no decoding, whatever else runs on it).
        nonisolated let decodeThreads = OSAllocatedUnfairLock(initialState: (all: 0, onMain: 0))
        #endif
        private var settlingShown = false
        /// Changes the shown channel brought ahead of the kept one, by `rev`, until the order gives them.
        private var heldChanges: [UInt64: [String: Any]] = [:]
        /// What the read loop takes, one at a time: both channels' lines and the held events' timer.
        private enum Arrival: Sendable {
            case line(Data, shown: Bool)
            case heldCheck
        }
        private var arrive: AsyncStream<Arrival>.Continuation?

        /// Opens the bytes channel (``ChiefDaemonBackend/BytesChannel``); nil: bytes share `client`.
        private let openBytes: BytesChannel?
        /// The bytes channel being opened or open; a failed request drops it, and the next opens another.
        private var bytesOpening: Task<DaemonClient?, Never>?

        init(client: DaemonClient, identity: ChiefIdentity, conversationID: String?, preferences: ChiefPreferences,
             movies: ChiefMacMovies? = nil, keptBytes: ChiefAttachmentBytes = .shared, keptScope: String? = nil,
             bytesChannel: BytesChannel? = nil, shownChannel: ChiefShownChannel? = nil) {
            openBytes = bytesChannel
            self.shownChannel = shownChannel
            order = shownChannel?.order()
            self.keptBytes = keptBytes
            self.keptScope = keptScope
            self.client = client
            self.identity = identity
            self.conversationID = conversationID
            self.preferences = preferences
            movieSource.set(movies)
            wire = ChiefWire(identity: identity)
        }

        // MARK: Requests

        /// Sends one command and returns its `data` object, or throws the
        /// daemon's refusal (`error_code` / reason) as a backend error.
        func call(_ cmd: String, _ params: sending [String: Any] = [:]) async throws -> [String: Any] {
            try Self.data(try await client.request(cmd, params: params), cmd: cmd)
        }

        /// The client attachment bytes go over: the bytes channel, opened at its first use, else
        /// (none given, or it does not open) the conversation's own.
        private func bytesClient() async -> DaemonClient {
            guard let openBytes else { return client }
            if bytesOpening == nil {
                bytesOpening = Task { try? await openBytes() }
            }
            if let opened = await bytesOpening?.value { return opened }
            bytesOpening = nil
            return client
        }

        /// `call` over the bytes channel. A request that fails there closes it, so the next opens a new one.
        func bytesCall(_ cmd: String, _ params: sending [String: Any]) async throws -> [String: Any] {
            let bytes = await bytesClient()
            do {
                return try Self.data(try await bytes.request(cmd, params: params), cmd: cmd)
            } catch {
                if bytes !== client, !(error is ConversationBackendError) {
                    bytesOpening = nil
                    await bytes.close()
                }
                throw error
            }
        }

        /// ``call(_:_:)`` for a read whose reply may be large or wait behind one (a page, a
        /// file's chunk): it is given up when the channel brought nothing for the reply window,
        /// not 15 s after it was asked (`DaemonClient.requestReceiving`). The owner still sends
        /// a reply the phone stopped waiting for, so on the cellular relay a 2.7 MB chunk that
        /// needed 18 to 34 s was dropped at 15 s and asked for again, and the page reads behind
        /// it timed out too: 58 of 66 MB that session were replies nobody waited for (2026-12-11).
        func receive(_ cmd: String, _ params: sending [String: Any] = [:]) async throws -> [String: Any] {
            try Self.data(try await client.requestReceiving(cmd, params: params).data, cmd: cmd)
        }

        /// ``call(_:_:)`` for what the person does in the conversation (a send, a reaction, typing):
        /// on the shown channel while there is one. Pages and attachment bytes stay on the kept one.
        func say(_ cmd: String, _ params: sending [String: Any] = [:]) async throws -> [String: Any] {
            try Self.data(try await (shown ?? client).request(cmd, params: params), cmd: cmd)
        }

        /// ``receive(_:_:)`` over the bytes channel: a chunk's reply is given up when that channel
        /// brought nothing for the reply window. A request that fails there closes it, so the
        /// next opens a new one.
        func bytesReceive(_ cmd: String, _ params: sending [String: Any]) async throws -> [String: Any] {
            let bytes = await bytesClient()
            do {
                return try Self.data(try await bytes.requestReceiving(cmd, params: params).data, cmd: cmd)
            } catch {
                if bytes !== client, !(error is ConversationBackendError) {
                    bytesOpening = nil
                    await bytes.close()
                }
                throw error
            }
        }

        /// A reply line's `data` object, or the daemon's refusal as a backend error.
        static func data(_ line: Data, cmd: String) throws -> [String: Any] {
            guard let reply = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                throw ConversationBackendError(code: -32700, message: "bad reply to \(cmd)")
            }
            if reply["ok"] as? Bool == false {
                let error = reply["error"]
                let text = (error as? [String: Any])?["message"] as? String ?? error as? String ?? "\(cmd) failed"
                let code = (error as? [String: Any])?["error_code"] as? String ?? reply["error_code"] as? String
                throw ConversationBackendError(code: -32000, message: code.map { "\($0): \(text)" } ?? text)
            }
            return reply["data"] as? [String: Any] ?? [:]
        }

        /// The Chief conversation: the given id, else the one the Mac's Home
        /// shows. Chief that the Mac has not started yet is an honest error.
        func resolve() async throws -> String {
            if let conversationID { return conversationID }
            let list = try await call("conversation-list")
            guard let id = wire.chiefConversation(in: list["conversations"] as? [[String: Any]] ?? []) else {
                throw ConversationBackendError(code: -2, message: ChiefDaemonBackend.notStarted)
            }
            conversationID = id
            return id
        }

        func updateListState(_ change: ConversationListStateChange) async throws -> ConversationInfo {
            let id = try await resolve()
            if let muted = change.muted { preferences.setMuted(muted, id) }
            if let receipts = change.sendReadReceipts {
                preferences.setSendsReadReceipts(receipts, id)
                // Turning receipts back on reports where this phone has read to.
                if receipts, let lastRead = lastReadHere ?? preferences.readHere(id) { await markRead(lastRead) }
            }
            guard var info = info ?? wire.info(["id": id]) else {
                throw ConversationBackendError(code: -4, message: "no conversation")
            }
            info.listState = preferences.listState(id)
            self.info = info
            return info
        }

        func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage {
            var parts: [[String: Any]] = draft.attachmentIDs.compactMap { uploadedParts[$0] }
            if !draft.text.isEmpty || parts.isEmpty { parts.append(wire.textPart(draft.text, mentions: draft.mentions)) }
            var op: [String: Any] = ["kind": "message.send", "client_msg_id": draft.clientMessageID, "parts": parts]
            if let reply = draft.replyToID { op["reply_to"] = ["message_id": reply, "part_index": 0] }
            return try await self.op(op, idempotencyKey: draft.clientMessageID)
        }

        func upload(_ data: Data, mimeType: String, name: String, width: Int?, height: Int?, file: ConversationFileInfo?,
                    video: ConversationVideoInfo? = nil) async throws -> ConversationAttachment {
            let id = try await resolve()
            let hash = Self.sha256(data)
            var begin: [String: Any] = [
                "op": "begin", "conversation": id, "sha256": hash, "byte_count": data.count,
                "mime_type": mimeType, "name": name,
            ]
            if let width, width > 0 { begin["width"] = width }
            if let height, height > 0 { begin["height"] = height }
            // A video's length and poster (spec/commands.md: `duration_ms`, `poster {sha256, byte_count, mime_type}`).
            let poster = video?.poster.map { (data: $0, hash: Self.sha256($0)) }
            if let durationMs = video?.durationMs, durationMs > 0 { begin["duration_ms"] = durationMs }
            if let poster {
                begin["poster"] = ["sha256": poster.hash, "byte_count": poster.data.count, "mime_type": "image/jpeg"]
            }
            let started = try await bytesCall("conversation-attachment-upload", begin)
            if let upload = started["upload"] as? String {
                // The pieces the owner still needs: the original, and a declared poster.
                let needs = started["needs"] as? [String] ?? ["original"]
                for piece in needs {
                    guard let bytes = piece == "original" ? data : piece == "poster" ? poster?.data : nil else { continue }
                    var offset = 0
                    repeat {
                        let chunk = bytes.subdata(in: offset..<min(bytes.count, offset + Self.chunkBytes))
                        _ = try await bytesCall("conversation-attachment-upload", [
                            "op": "chunk", "upload": upload, "piece": piece, "offset": offset,
                            "data": chunk.base64EncodedString(),
                        ])
                        offset += chunk.count
                    } while offset < bytes.count
                }
                _ = try await bytesCall("conversation-attachment-upload", ["op": "commit", "upload": upload])
            }
            // A video's bytes (up to 100 MB) are not kept here: the sent row keeps its own copy, and
            // a video is read again when it is played. Its poster stays, to draw the bubble.
            // What this phone sent is kept like what it read: no later connection or launch reads
            // its own picture back from the Mac.
            if video == nil {
                attachmentBytes[hash] = data
                keptBytes.keep(data, hash: hash, scope: keptScope)
            }
            var part: [String: Any] = [
                "type": "attachment", "hash": hash, "name": name, "mime_type": mimeType, "byte_count": data.count,
            ]
            if let width, width > 0 { part["width"] = width }
            if let height, height > 0 { part["height"] = height }
            if let durationMs = video?.durationMs, durationMs > 0 { part["duration_ms"] = durationMs }
            // The owner's record of a hash is its first upload's, and a part must name the bytes as
            // that record does (type, size, poster, preview) or the send is refused
            // (`attachment_mismatch`). So bytes it already held are named from the record it
            // answered with, never from this upload's own words: a first send and one sent again
            // from the outbox build the same part here, whatever type each called the bytes.
            let stored = started["stored"] as? [String: Any]
            if let stored {
                if let kept = stored["mime_type"] as? String { part["mime_type"] = kept }
                if let kept = stored["byte_count"] as? Int { part["byte_count"] = kept }
                if let kept = stored["poster"] as? [String: Any] { part["poster"] = kept }
                if let kept = stored["preview"] as? [String: Any] { part["preview"] = kept }
            } else if let poster {
                part["poster"] = ["hash": poster.hash, "mime_type": "image/jpeg", "byte_count": poster.data.count]
            }
            if let posterHash = ChiefWire.posterHash(part), let poster, posterHash == poster.hash {
                attachmentBytes[posterHash] = poster.data
                keptBytes.keep(poster.data, hash: posterHash, scope: keptScope)
            }
            let attachment = wire.attachment(part, bytes: data, poster: ChiefWire.posterHash(part).flatMap { attachmentBytes[$0] }) ?? ConversationAttachment(
                id: "att:\(hash)", kind: .file, width: 0, height: 0, url: nil, localData: data, file: file
            )
            uploadedParts[attachment.id] = part
            return attachment
        }

        /// One attachment read a message waits for: `key` is the hash its bytes are kept under (a
        /// video's poster hash), `seq` its message's.
        private struct WantedBytes {
            var key: String
            var hash: String
            var variant: String
            var seq: Int
        }
        /// Reads wanted and not begun; the newest message's first.
        private var wanted: [WantedBytes] = []
        /// Keys wanted or being read.
        private var bytesAsked: Set<String> = []
        /// The newest wire form of each message that shows without some attachment's bytes, drawn again as they are read.
        private var waitingForBytes: [String: [String: Any]] = [:]
        private var bytesReader: Task<Void, Never>?

        /// Asks for the bytes of every attachment part of `object` not read yet (a video: its poster
        /// only; its own bytes when it is played, ``read(hash:variant:)``). The message shows at once
        /// without them and is drawn again as each is read: a page with photos used to wait for every
        /// byte of them, and a new message with a photo held every event behind it.
        private func readAttachments(for object: [String: Any], fromPage: Bool) {
            guard let id = object["id"] as? String else { return }
            let seq = (object["seq"] as? NSNumber)?.intValue ?? Int.max
            var missing = false
            for part in object["parts"] as? [[String: Any]] ?? [] where part["type"] as? String == "attachment" {
                guard let hash = part["hash"] as? String else { continue }
                let video = (part["mime_type"] as? String ?? "").hasPrefix("video/")
                guard let key = video ? ChiefWire.posterHash(part) : hash else { continue }
                if attachmentBytes[key] != nil { continue }
                if let kept = keptBytes.data(key, scope: keptScope) {
                    attachmentBytes[key] = kept
                    continue
                }
                missing = true
                if bytesAsked.insert(key).inserted {
                    wanted.append(WantedBytes(key: key, hash: hash, variant: video ? "poster" : "original", seq: seq))
                }
            }
            // The newest form waits (an edit or unsend replaces it); a page never replaces an
            // event's form, which may be newer.
            if missing {
                if waitingForBytes[id] == nil || !fromPage { waitingForBytes[id] = object }
            } else if !fromPage {
                waitingForBytes[id] = nil
            }
            guard bytesReader == nil, !wanted.isEmpty else { return }
            bytesReader = Task { await self.readWanted() }
        }

        /// Reads the wanted attachments one at a time, the newest message's first (the one on screen).
        private func readWanted() async {
            while !Task.isCancelled, let index = wanted.indices.max(by: { wanted[$0].seq < wanted[$1].seq }) {
                let next = wanted.remove(at: index)
                guard let data = await read(hash: next.hash, variant: next.variant, chunk: Self.readChunkBytes) else {
                    // Not read: the next time a message naming it decodes, it is asked for again.
                    bytesAsked.remove(next.key)
                    continue
                }
                attachmentBytes[next.key] = data
                keptBytes.keep(data, hash: next.key, scope: keptScope)
                redraw(naming: next.key)
            }
            bytesReader = nil
        }

        /// Draws again every waiting message that names `key`; one with all its bytes waits no more.
        private func redraw(naming key: String) {
            for (id, object) in waitingForBytes {
                var names = false
                var whole = true
                for part in object["parts"] as? [[String: Any]] ?? [] where part["type"] as? String == "attachment" {
                    let video = (part["mime_type"] as? String ?? "").hasPrefix("video/")
                    guard let partKey = video ? ChiefWire.posterHash(part) : part["hash"] as? String else { continue }
                    if partKey == key { names = true }
                    if attachmentBytes[partKey] == nil { whole = false }
                }
                guard names else { continue }
                if whole { waitingForBytes[id] = nil }
                if let message = wire.message(object, peerReadSeq: peerReadSeq, bytes: attachmentBytes, movies: movies[id] ?? [:]) {
                    yieldMessage(message)
                }
            }
        }

        /// One variant of an attachment (`original` or a video's `poster`), read whole in chunks.
        /// Only a whole file is returned (a half would draw as a broken image for good). A read
        /// that stopped partway gives nil and keeps what it brought of an original, so the next
        /// time the message decodes, on this link or the next, it asks for the rest only.
        func read(hash: String, variant: String, chunk: Int = Core.readChunkBytes) async -> Data? {
            guard let id = conversationID else { return nil }
            // Only an original is the bytes its hash names: its first bytes can be kept under the
            // hash and the whole checked against it. A poster is small and read in one piece.
            let resumes = variant == "original"
            var data = resumes ? keptBytes.part(hash) ?? Data() : Data()
            let resumed = !data.isEmpty
            while true {
                // A fresh dictionary each call (it is sent to the link): the original is the owner's
                // default, asked as before, so an older Mac reads it the same.
                guard let chunk = try? await bytesReceive("conversation-attachment-read", Self.readParams(
                    conversation: id, hash: hash, offset: data.count, variant: variant, length: chunk
                )), let text = chunk["data"] as? String, let bytes = Data(base64Encoded: text) else {
                    if resumes { keptBytes.keepPart(data, hash: hash) }
                    return nil
                }
                data.append(bytes)
                if chunk["eof"] as? Bool ?? true || bytes.isEmpty { break }
            }
            if resumes { keptBytes.keepPart(nil, hash: hash) }
            // Bytes joined across two reads are shown only when they are the file the hash names.
            if resumed, Self.sha256(data) != hash.lowercased() { return nil }
            return data.isEmpty ? nil : data
        }

        /// `length` bytes of an original from `offset` (fewer at its end), read in ``readChunkBytes``
        /// pieces, with the file's size. Each piece's answer must start where it was asked.
        func readRange(hash: String, offset: Int64, length: Int) async throws -> ConversationVideoRange {
            guard let id = conversationID else {
                throw ConversationBackendError(code: -4, message: "the conversation is not open")
            }
            var data = Data()
            var byteCount: Int64 = -1
            while data.count < length {
                let at = offset + Int64(data.count)
                let piece = min(Self.readChunkBytes, length - data.count)
                let chunk = try await bytesReceive("conversation-attachment-read", Self.readParams(
                    conversation: id, hash: hash, offset: Int(at), variant: "original", length: piece
                ))
                guard let text = chunk["data"] as? String, let bytes = Data(base64Encoded: text) else {
                    throw ConversationBackendError(code: -4, message: "the video could not be read")
                }
                if let answered = (chunk["offset"] as? NSNumber)?.int64Value, answered != at {
                    throw ConversationBackendError(code: -4, message: "the video read started at another offset")
                }
                if let total = (chunk["byte_count"] as? NSNumber)?.int64Value { byteCount = total }
                data.append(bytes)
                if chunk["eof"] as? Bool ?? true || bytes.isEmpty { break }
            }
            return ConversationVideoRange(data: data, byteCount: byteCount)
        }

        /// `conversation-attachment-read`'s parameters for one chunk; `variant` only when it is not
        /// the original.
        static func readParams(conversation: String, hash: String, offset: Int, variant: String,
                               length: Int = Core.chunkBytes) -> [String: Any] {
            var params: [String: Any] = ["conversation": conversation, "hash": hash, "offset": offset, "length": length]
            if variant != "original" { params["variant"] = variant }
            return params
        }

        static func sha256(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        /// A wire message, with the attachment bytes this phone has. The rest and its recordings are read
        /// after it shows (a placeholder or a link until then), so a file never holds the transcript back.
        /// `fromPage`: the object came from a history page, which may be older than an event this actor
        /// took while the page was on its way. `readsAttachments`: false for a page nobody draws.
        private func decode(_ object: [String: Any], fromPage: Bool = false, readsAttachments: Bool = true) -> ConversationMessage? {
            #if DEBUG
            let onMain = pthread_main_np() != 0
            decodeThreads.withLock { $0.all += 1; if onMain { $0.onMain += 1 } }
            #endif
            if readsAttachments { readAttachments(for: object, fromPage: fromPage) }
            let asked = ChiefQuestionFeed.questions(in: object)
            questionFeed.update(asked.questions, seq: asked.seq, messageID: object["id"] as? String)
            if let id = object["id"] as? String { failureLog.record(wire.failure(object), messageID: id) }
            readMovies(for: object, fromPage: fromPage)
            let id = object["id"] as? String ?? ""
            return wire.message(object, peerReadSeq: peerReadSeq, bytes: attachmentBytes, movies: movies[id] ?? [:])
        }

        /// Reads the Mac's recordings (``ChiefLocalVideo``), set at init or by the session
        /// (``ChiefDaemonBackend/useMovies(_:)``); none: they stay links.
        nonisolated let movieSource = ChiefMacMovieSource()
        /// Recordings read, by message id, then by the Mac's path.
        private var movies: [String: [String: ChiefMacMovie]] = [:]
        /// "message id \n path": each message asks for each of its recordings once, read or not.
        private var moviesAsked: Set<String> = []
        /// The newest wire form of each message whose recordings are being read, drawn again as each is read.
        private var waitingForMovies: [String: [String: Any]] = [:]
        /// Reads running per message id.
        private var movieReads: [String: Int] = [:]
        /// The reads, cancelled when the conversation closes.
        private var movieTasks: [Task<Void, Never>] = []

        /// The most recordings one message reads on its own, and how far back in the conversation (by seq) a
        /// message still reads them: scrolling back through old pages never starts downloads.
        static let moviesPerMessage = 3
        static let movieMessagesBack = 50

        /// Starts reading the recordings `object` names that this message never asked for; when one is read,
        /// the message is drawn again with its video bubble. Each message reads its own copy (a path recorded
        /// again for a later message is read again).
        private func readMovies(for object: [String: Any], fromPage: Bool) {
            guard let movieSource = movieSource.current, let id = object["id"] as? String else { return }
            let current = object["author"] as? String != identity.meID
                && (object["retracted_at"] == nil || object["retracted_at"] is NSNull)
            // The newest form waits for the reads (an edit or unsend replaces it); a page never replaces an
            // event's form, which may be newer.
            if waitingForMovies[id] != nil, !fromPage || !current { waitingForMovies[id] = current ? object : nil }
            guard current else { return }
            let seq = (object["seq"] as? NSNumber)?.intValue ?? 0
            guard seq > lastSeq - Self.movieMessagesBack else { return }
            let named = ChiefLocalVideo.paths(in: wire.text(parts: object["parts"] as? [[String: Any]] ?? []))
                .prefix(Self.moviesPerMessage)
            let paths = named.filter { moviesAsked.insert("\(id)\n\($0)").inserted }
            guard !paths.isEmpty else { return }
            if waitingForMovies[id] == nil { waitingForMovies[id] = object }
            movieReads[id, default: 0] += 1
            let task = Task {
                for path in paths {
                    guard !Task.isCancelled else { break }
                    guard let movie = await movieSource.load(path) else { continue }
                    await self.movieRead(movie, path: path, messageID: id)
                }
                await self.moviesSettled(messageID: id)
            }
            movieTasks.append(task)
        }

        private func movieRead(_ movie: ChiefMacMovie, path: String, messageID id: String) {
            movies[id, default: [:]][path] = movie
            guard let object = waitingForMovies[id],
                  let message = wire.message(object, peerReadSeq: peerReadSeq, bytes: attachmentBytes, movies: movies[id] ?? [:])
            else { return }
            yieldMessage(message)
        }

        /// A message whose reads all ended waits no more (a recording not read stays a link).
        private func moviesSettled(messageID id: String) {
            movieReads[id, default: 1] -= 1
            if movieReads[id] ?? 0 <= 0 {
                movieReads[id] = nil
                waitingForMovies[id] = nil
            }
        }

        func op(_ op: sending [String: Any], idempotencyKey: String = UUID().uuidString) async throws -> ConversationMessage {
            try await self.op(op, idempotencyKey: idempotencyKey, expectMessage: true)!
        }

        /// One `conversation-op`; with `expectMessage` the message it made or changed.
        @discardableResult
        func op(_ op: sending [String: Any], idempotencyKey: String = UUID().uuidString, expectMessage: Bool) async throws -> ConversationMessage? {
            let id = try await resolve()
            // The conversation changes with this: the connection's snapshot is not its newest page any more.
            newest = nil
            let result = try await say("conversation-op", ["conversation": id, "idempotency_key": idempotencyKey, "op": op])
            guard expectMessage else { return nil }
            guard let change = result["change"] as? [String: Any], let object = change["message"] as? [String: Any],
                  let message = decode(object) else {
                throw ConversationBackendError(code: -4, message: "conversation-op returned no message")
            }
            remember(message)
            return message
        }

        func answer(messageID: String, partIndex: Int, answer: JSONValue,
                    signer: any ChiefAnswerSigning) async throws -> ConversationMessage {
            let id = try await resolve()
            let approval = try await signer.approval(conversation: id, messageID: messageID, partIndex: partIndex, answer: answer)
            let answerObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(answer), options: .fragmentsAllowed)
            guard let approvalObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(approval)) as? [String: Any] else {
                throw ConversationBackendError(code: -32602, message: "the approval is not a JSON object")
            }
            let op: [String: Any] = ["kind": "question.answer", "message_id": messageID, "part_index": partIndex, "answer": answerObject]
            let result = try await call("conversation-op", ["conversation": id, "idempotency_key": UUID().uuidString,
                                                            "op": op, "approval": approvalObject])
            guard let change = result["change"] as? [String: Any], let object = change["message"] as? [String: Any],
                  let message = decode(object) else {
                throw ConversationBackendError(code: -4, message: "conversation-op returned no message")
            }
            remember(message)
            return message
        }

        func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage {
            var latest: ConversationMessage?
            if let current = known[messageID]?.reactions.first(where: { $0.participantID == identity.meID })?.reaction, current != reaction {
                latest = try await op(["kind": "reaction.remove", "message_id": messageID, "part_index": 0, "reaction": wire.wireKind(current)])
            }
            if let reaction, known[messageID]?.reactions.contains(where: { $0.participantID == identity.meID && $0.reaction == reaction }) != true {
                latest = try await op(["kind": "reaction.add", "message_id": messageID, "part_index": 0, "reaction": wire.wireKind(reaction)])
            }
            guard let message = latest ?? known[messageID] else {
                throw ConversationBackendError(code: 404, message: "unknown message")
            }
            return message
        }

        func typing(_ on: Bool) async {
            guard let id = try? await resolve() else { return }
            _ = try? await say("conversation-typing", ["conversation": id, "on": on])
        }

        /// Where this phone has read to, whether or not it told the Mac.
        private var lastReadHere: Int?

        func markRead(_ seq: Int) async {
            guard let id = try? await resolve() else { return }
            lastReadHere = max(lastReadHere ?? preferences.readHere(id) ?? 0, seq)
            // Send Read Receipts off: the read position stays on this phone
            // (kept, so a new backend after a reconnect still knows it).
            guard preferences.sendsReadReceipts(id) else {
                if let lastReadHere, preferences.readHere(id) != lastReadHere { preferences.setReadHere(lastReadHere, id) }
                yieldReadState(lastRead: seq)
                return
            }
            _ = try? await call("conversation-op", [
                "conversation": id, "idempotency_key": UUID().uuidString, "op": ["kind": "read_cursor.set", "seq": seq],
            ])
            yieldReadState(lastRead: seq)
        }

        /// The newest page for a reader that follows the connection (the store after `.connected`,
        /// the history sync): the snapshot the connection read, while nothing changed since, else
        /// a read of its own. Each used to read the same page again behind the connection's.
        func newestPage(limit: Int, readsAttachments: Bool = true) async throws -> ConversationHistoryPage {
            if connecting {
                // The connection's own snapshot is on its way: it is this page.
                await withCheckedContinuation { connectWaiters.append($0) }
            }
            guard let newest, newest.rev == rev, limit <= Self.newestTail else {
                return try await history(beforeSeq: nil, limit: limit, readsAttachments: readsAttachments)
            }
            var messages: [ConversationMessage] = []
            for object in (newest.snapshot["messages"] as? [[String: Any]] ?? []).suffix(max(1, limit)) {
                if let message = decode(object, fromPage: true, readsAttachments: readsAttachments) { messages.append(message) }
            }
            messages.forEach(remember)
            return ConversationHistoryPage(messages: messages, hasMore: (messages.first?.seq ?? 1) > 1)
        }

        func history(beforeSeq: Int?, limit: Int, readsAttachments: Bool = true) async throws -> ConversationHistoryPage {
            let id = try await resolve()
            let objects: [[String: Any]]
            if let beforeSeq {
                let page = try await receive("conversation-history", ["conversation": id, "before_seq": beforeSeq, "limit": min(500, max(1, limit))])
                objects = page["messages"] as? [[String: Any]] ?? []
            } else {
                let snapshot = try await receive("conversation-snapshot", ["conversation": id, "tail": min(500, max(1, limit))])
                // Not the event cursor: this page goes to whoever asked (a
                // resync, a test, not always the store) and covers only its
                // tail, so an event the snapshot already counted must still
                // be applied when it lands. Only `connect` moves `rev` off a
                // snapshot, and its `.connected` makes the store refetch.
                if let summary = snapshot["conversation"] as? [String: Any] { absorb(summary, movingRev: false) }
                objects = snapshot["messages"] as? [[String: Any]] ?? []
            }
            var messages: [ConversationMessage] = []
            for object in objects {
                if let message = decode(object, fromPage: true, readsAttachments: readsAttachments) { messages.append(message) }
            }
            messages.forEach(remember)
            return ConversationHistoryPage(messages: messages, hasMore: (messages.first?.seq ?? 1) > 1)
        }

        // MARK: Session

        func run(_ continuation: AsyncStream<ConversationBackendEvent>.Continuation) async {
            self.continuation = continuation
            do {
                // A conversation named at init (the link's probe, a row of Home) needs no list.
                let named = conversationID != nil
                let id = try await resolve()
                do {
                    try await connect(id: id, lagged: false, subscribing: true)
                } catch let refusal as ConversationBackendError {
                    // A Mac from before a phone had its owner's rights (cmux#75488) answers for a
                    // conversation only after its channel read the list: read it, once, and ask again.
                    guard named else { throw refusal }
                    _ = try await call("conversation-list")
                    try await connect(id: id, lagged: false, subscribing: true)
                }
            } catch {
                continuation.yield(.disconnected(reason: (error as? ConversationBackendError)?.message ?? "\(error)"))
                return
            }
            // One reader for both channels, so events are applied one at a time whichever brought them.
            let (arrivals, arrive) = AsyncStream<Arrival>.makeStream(bufferingPolicy: .unbounded)
            self.arrive = arrive
            // On screen before the first connect: the shown channel opens now.
            Task { await self.settleShown() }
            let kept = Task { [client] in
                for await line in client.events { arrive.yield(.line(line, shown: false)) }
                arrive.finish()
            }
            for await arrival in arrivals {
                switch arrival {
                case .line(let line, let shown): await route(line, shown: shown)
                case .heldCheck: await checkHeld()
                }
            }
            kept.cancel()
            self.arrive = nil
            await dropShown()
            continuation.yield(.disconnected(reason: "daemon channel closed"))
        }

        // MARK: On screen

        /// Opens or closes the shown channel until it matches ``onScreen``.
        func settleShown() async {
            guard let shownChannel, order != nil, !settlingShown else { return }
            settlingShown = true
            defer { settlingShown = false }
            while onScreen.withLock({ $0 }) != (shown != nil) {
                guard onScreen.withLock({ $0 }) else {
                    await dropShown()
                    continue
                }
                // Before the first connect there is no reader yet: `run` settles again.
                guard let arrive, let opened = try? await shownChannel.open() else { return }
                do {
                    _ = try Self.data(try await opened.request("subscribe"), cmd: "subscribe")
                } catch {
                    await opened.close()
                    return
                }
                shown = opened
                Task { [weak self] in
                    for await line in opened.events { arrive.yield(.line(line, shown: true)) }
                    await self?.shownEnded(opened)
                }
            }
        }

        /// The shown channel closed under us (its lane went): the kept one goes on alone.
        private func shownEnded(_ client: DaemonClient) {
            if shown === client { shown = nil }
        }

        /// Whether sends go on the shown channel now (tests: wait for it rather than for its `subscribe`).
        var showing: Bool { shown != nil }

        private func dropShown() async {
            let old = shown
            shown = nil
            await old?.close()
        }

        private static func nowMs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000_000 }

        /// A change event of this conversation from either channel, in the order's hands.
        private func changed(_ incoming: UInt64, _ change: [String: Any], shown: Bool, order: any ChiefEventOrdering) async {
            switch order.offer(cursor: rev, shown: shown, rev: incoming, nowMs: Self.nowMs()) {
            case .drop:
                return
            case .apply:
                rev = incoming
                newest = nil
                await apply(change)
                await applyHeld(order)
            case .hold:
                heldChanges[incoming] = change
                let limit = order.holdLimitMs
                Task { [arrive] in
                    try? await Task.sleep(for: .milliseconds(limit + 50))
                    arrive?.yield(.heldCheck)
                }
            case .resync:
                guard let id = conversationID else { return }
                try? await connect(id: id, lagged: true)
                await applyHeld(order)
            }
        }

        /// Applies the held changes that are next, in order, and forgets those the cursor passed.
        private func applyHeld(_ order: any ChiefEventOrdering) async {
            while let next = order.next(cursor: rev, nowMs: Self.nowMs()), let change = heldChanges.removeValue(forKey: next) {
                rev = next
                newest = nil
                await apply(change)
            }
            heldChanges = heldChanges.filter { $0.key > rev }
        }

        /// Held changes the kept channel never filled are missed events: resync, as for a gap.
        private func checkHeld() async {
            guard let order, let id = conversationID else { return }
            await applyHeld(order)
            guard order.overdue(cursor: rev, nowMs: Self.nowMs()) else { return }
            try? await connect(id: id, lagged: true)
            await applyHeld(order)
        }

        /// Reads the conversation and its newest page in one snapshot, and tells the store it is
        /// connected. `subscribing`: the connection's first, sent right behind `subscribe` without
        /// waiting for its answer (the owner answers a connection's lines in order), so opening Chief is one round trip after
        /// the conversation is known, where it was `subscribe`, a `tail: 1` snapshot and then the page.
        private func connect(id: String, lagged: Bool, subscribing: Bool = false) async throws {
            connecting = true
            defer {
                connecting = false
                let waiters = connectWaiters
                connectWaiters = []
                waiters.forEach { $0.resume() }
            }
            newest = nil
            let snapshot: [String: Any]
            if subscribing {
                // Each write is done before the next, so the owner reads `subscribe` first: no
                // change falls between the snapshot and the events.
                let subscribe = try await client.submit("subscribe")
                let read = try await client.submit("conversation-snapshot", params: ["conversation": id, "tail": Self.newestTail], receiving: true)
                _ = try Self.data(try await client.reply(to: subscribe), cmd: "subscribe")
                snapshot = try Self.data(try await client.reply(to: read), cmd: "conversation-snapshot")
            } else {
                snapshot = try await receive("conversation-snapshot", ["conversation": id, "tail": Self.newestTail])
            }
            guard let summary = snapshot["conversation"] as? [String: Any], var info = wire.info(summary) else {
                throw ConversationBackendError(code: -4, message: "conversation-snapshot returned no conversation")
            }
            info.listState = preferences.listState(id)
            self.info = info
            absorb(summary)
            newest = (rev, snapshot)
            continuation?.yield(.connected(info: info, meID: identity.meID, lagged: lagged))
            // With receipts off the Mac's cursor lags what this phone read.
            let server = wire.readCursor(summary, of: identity.meID)
            let here = lastReadHere ?? preferences.readHere(id) ?? 0
            yieldReadState(lastRead: preferences.sendsReadReceipts(id) ? server : max(server, here))
        }

        /// Takes a conversation summary's counters. `movingRev` advances the
        /// live-event cursor too, so events up to that `rev` are dropped as
        /// already seen: right only when the store refetches from it.
        private func absorb(_ summary: [String: Any], movingRev: Bool = true) {
            if movingRev { rev = max(rev, (summary["rev"] as? NSNumber)?.uint64Value ?? 0) }
            lastSeq = max(lastSeq, (summary["last_seq"] as? NSNumber)?.intValue ?? 0)
            peerReadSeq = max(peerReadSeq, wire.readCursor(summary, of: identity.chiefID))
        }

        private func yieldReadState(lastRead: Int) {
            let unread = known.values.filter { ($0.seq ?? 0) > lastRead && $0.senderID != identity.meID }.count
            continuation?.yield(.readState(ConversationReadState(lastReadSeq: lastRead, unreadCount: unread, headSeq: lastSeq)))
        }

        private func remember(_ message: ConversationMessage) {
            known[message.id] = message
            lastSeq = max(lastSeq, message.seq ?? 0)
        }

        private func yieldMessage(_ message: ConversationMessage) {
            remember(message)
            eventSeq += 1
            continuation?.yield(.message(message, eventSeq: eventSeq))
        }

        /// Fetches the conversation again (after an unconfirmed answer):
        /// the store refetches the newest page, and the question feed hears
        /// whether the Mac has the answer.
        func resync() async throws {
            let id = try await resolve()
            try await connect(id: id, lagged: true)
            // Read the newest page here too (the snapshot just read), so the feed is settled when this returns.
            _ = try await newestPage(limit: 50)
        }

        /// Draws Chief with `text` (nil: the default "C") from now on, and
        /// tells the store, so the header and every avatar change in place.
        func applyAvatar(_ text: String?) {
            let avatar = text ?? ChiefIdentity.defaultAvatar
            guard avatar != identity.avatar else { return }
            identity.avatar = avatar
            wire = ChiefWire(identity: identity)
            guard var info else { return }
            info.participants = info.participants.map { participant in
                guard participant.id == identity.chiefID else { return participant }
                var changed = participant
                changed.initials = avatar
                return changed
            }
            self.info = info
            continuation?.yield(.conversationChanged(info))
        }

        func route(_ line: Data, shown: Bool = false) async {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let event = object["event"] as? String else { return }
            // The Mac's Chief Settings changed the avatar (capability
            // chief-profile-events-v1): no conversation, only the text.
            if event == ChiefDaemonBackend.profileEvent {
                // Only an explicit `avatar` changes it: null clears it (a
                // picture, or none); a profile event about something else
                // (no key) leaves Chief as drawn (R2-6).
                if object.keys.contains("avatar") {
                    applyAvatar(ChiefEngineReport.avatarText(object["avatar"] as? String))
                }
                return
            }
            guard object["conversation"] as? String == conversationID else { return }
            switch event {
            case "conversation-typing":
                guard let who = object["participant"] as? String, who != identity.meID else { return }
                continuation?.yield(.typing(participantID: who, isTyping: object["on"] as? Bool ?? false))
            case "conversation-changed":
                let incoming = (object["rev"] as? NSNumber)?.uint64Value ?? 0
                if let order {
                    await changed(incoming, object["change"] as? [String: Any] ?? [:], shown: shown, order: order)
                    return
                }
                guard incoming > rev else { return }
                if incoming > rev + 1, let id = conversationID {
                    // Missed ops: resync, and the store refetches the newest page.
                    // The snapshot sets `rev`; if it fails, the next event finds
                    // the same gap and tries again (moving `rev` first lost the
                    // missed messages until some later gap).
                    try? await connect(id: id, lagged: true)
                    return
                }
                rev = incoming
                newest = nil
                await apply(object["change"] as? [String: Any] ?? [:])
            default:
                break
            }
        }

        private func apply(_ change: [String: Any]) async {
            switch change["kind"] as? String {
            case "message", "message-updated":
                if let object = change["message"] as? [String: Any], let message = decode(object) {
                    yieldMessage(message)
                }
            case "read-cursor":
                let seq = (change["seq"] as? NSNumber)?.intValue ?? 0
                guard let who = change["participant"] as? String else { return }
                if who == identity.meID {
                    yieldReadState(lastRead: seq)
                } else if who == identity.chiefID, seq > peerReadSeq {
                    let previous = peerReadSeq
                    peerReadSeq = seq
                    // Receipts: my messages Chief just read.
                    for var message in known.values.sorted(by: { ($0.seq ?? 0) < ($1.seq ?? 0) })
                    where message.senderID == identity.meID && (message.seq ?? 0) > previous && (message.seq ?? 0) <= seq {
                        message.delivery = .read(Date())
                        yieldMessage(message)
                    }
                }
            case "conversation":
                if let summary = change["conversation"] as? [String: Any], var info = wire.info(summary) {
                    info.listState = preferences.listState(info.id)
                    self.info = info
                    absorb(summary)
                    continuation?.yield(.conversationChanged(info))
                }
            default:
                break
            }
        }

        /// Ends the event stream and the daemon channel under it: without the
        /// channel's close its read loop and the Mac's connection stayed up
        /// for every conversation screen Home replaced.
        func close() async {
            movieTasks.forEach { $0.cancel() }
            movieTasks = []
            bytesReader?.cancel()
            wanted = []
            continuation?.finish()
            continuation = nil
            arrive?.finish()
            await dropShown()
            await client.close()
            if let bytes = await bytesOpening?.value { await bytes.close() }
            bytesOpening = nil
        }
    }
}

/// Signs one Chief question answer with the iPhone's approval key
/// (CmuxMobileLive `ChiefAnswerSigner`, cmux-mobile-host `chief_answers.rs`).
public protocol ChiefAnswerSigning: Sendable {
    /// `{approver, nonce, expiresAt, signature}` for this exact answer.
    func approval(conversation: String, messageID: String, partIndex: Int, answer: JSONValue) async throws -> JSONValue
}
