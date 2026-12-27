import CmuxAgentQuestion
import CmuxMobileArtifacts
import CmuxMobileTransport
import struct CmuxMobileModel.AgentHarnessChoice
import Foundation

/// What a session looks like in lists and the toolbar (acpmux `SessionSummary` subset).
public struct AgentSessionSummary: Hashable, Sendable, Identifiable {
    public enum Status: String, Hashable, Sendable { case idle, ready, running, waiting, disconnected, closed }

    public var id: String
    public var name: String
    public var harness: String
    public var agentName: String
    public var cwd: String
    public var workspaceTitle: String
    public var macName: String
    public var branch: String?
    public var status: Status
    /// The tab's Mac (tab ids repeat across Macs); empty when not known.
    public var macID: String
    /// The signed-in account that owns the Mac's artifact read. Empty for an
    /// unbound/standalone source, which then disables shared thumbnail caching.
    public var accountID: String
    /// The acpmux session the chat shows when the tab itself names none: a terminal tab's chat
    /// face (Toggle Terminal and Chat), a View Only chat of the session its agent runs.
    public var acpmuxSessionID: String?

    /// The harness as people name it ("Claude", "Codex", "OpenCode"), never a raw id: the
    /// composer's model menu nests the models under it, as the Mac's does.
    public var harnessDisplayName: String { Self.displayName(harness: harness) }

    /// The harness `harness` (an acpmux harness id) as people name it.
    public static func displayName(harness: String) -> String {
        switch harness.lowercased() {
        case "claude": "Claude"
        case "claude-cr": "Claude (CodeRouter)"
        case "codex": "Codex"
        case "opencode": "OpenCode"
        case "": "Agent"
        default: harness.prefix(1).uppercased() + harness.dropFirst()
        }
    }

    public init(
        id: String, name: String, harness: String, agentName: String, cwd: String, workspaceTitle: String,
        macName: String, branch: String? = nil, status: Status = .idle, macID: String = "", accountID: String = "",
        acpmuxSessionID: String? = nil
    ) {
        self.id = id
        self.acpmuxSessionID = acpmuxSessionID
        self.macID = macID
        self.accountID = accountID
        self.name = name
        self.harness = harness
        self.agentName = agentName
        self.cwd = cwd
        self.workspaceTitle = workspaceTitle
        self.macName = macName
        self.branch = branch
        self.status = status
    }
}

/// A session-scoped choice from the Mac. A nil route explicitly clears the chat override.
public struct AgentAccountChoice: Hashable, Sendable, Identifiable {
    public let routeID: String?
    public let name: String
    public let email: String?
    public let enabled: Bool
    public let signedIn: Bool
    public var active: Bool

    public var id: String? { routeID }
    public var available: Bool { enabled && signedIn }

    public init(id: String?, name: String, email: String? = nil, enabled: Bool = true,
                signedIn: Bool = true, active: Bool = false) {
        routeID = id
        self.name = name
        self.email = email
        self.enabled = enabled
        self.signedIn = signedIn
        self.active = active
    }

    public var displayName: String {
        guard let email, !email.isEmpty, name.caseInsensitiveCompare(email) != .orderedSame else { return name }
        return "\(name) (\(email))"
    }
}

/// One record from the session's event stream: an agent `session/update`, or an acpmux mux record.
public enum AgentSessionEvent: Hashable, Sendable {
    case update(ACPSessionUpdate)
    /// `user_message` (or the replayed prompt of a historical turn).
    case userMessage(text: String, promptId: String, turnId: String, attachments: [AgentAttachment], at: Date)
    /// The turn's prompt is another agent's message (its `_meta.provenance`, or the lane-gh
    /// broker's label): the transcript draws its card, not the person's bubble.
    case promptFrom(turnId: String, incoming: AgentIncoming)
    /// The turn's prompt is a background command's end that acpmux brought the agent
    /// (`bg-done-<task>`): the transcript draws the Mac's one line for it, not a card (``AgentBackgroundEnd``).
    case backgroundEnd(turnId: String, end: AgentBackgroundEnd)
    case queued(text: String, promptId: String, position: Int)
    /// The prompt left the queue: it ran (`dequeued`) or never will (`queue_removed`,
    /// `queue_declined`).
    case dequeued(promptId: String)
    /// A message steered into the running turn was taken back before the agent read it
    /// (acpmux `steer_withdrawn`): its row goes, as on the Mac.
    case steerWithdrawn(promptId: String)
    /// The agent's message was abandoned and sent again under a new id (acpmux
    /// `message_superseded`, a Codex retry of the model request): the old one's row goes.
    case messageSuperseded(messageId: String)
    /// A waiting prompt's text changed (`queue_updated`, Edit queued prompt).
    case queueUpdated(promptId: String, text: String)
    /// The waiting prompts' order (`queue_order`, Move up / Move down).
    case queueOrder([String])
    /// The daemon retried the failed turn under a new attempt id.
    case turnRetried(previousTurnID: String, turnID: String)
    case turnStarted(turnId: String, at: Date)
    /// `stopCause`: what stopped it (acpmux hub/stop_cause.rs), nil when the record names none.
    case turnResult(turnId: String, status: AgentTurn.Status, errorText: String?, at: Date, stopCause: String? = nil)
    /// The record seq of a turn's `turn_result`: the turn a fork through it keeps
    /// (`acp.session.fork {throughSeq}`, the Mac's Edit and Resend of an earlier prompt).
    case turnSeq(turnId: String, seq: Int)
    /// The record seq of a turn's prompt (`user_message`): what a bookmark on it marks.
    case promptSeq(turnId: String, seq: Int)
    /// The chat's bookmarks and pins changed (acpmux's `bookmarks` record): every marked seq.
    case bookmarks([Int])
    /// acpmux held the waiting prompts (`queue_paused`: a failed turn, or a person's Stop of
    /// agent messages) or let them go (`queue_resumed`). `reason`: the record's (`stop`), if any.
    case queuePaused(Bool, reason: String?)
    /// The agent's request to its model failed and it is trying again (Claude Code's
    /// `system/api_retry`): the running turn says so instead of a bare "Working".
    case retrying(attempt: Int, maxAttempts: Int, status: Int?, busy: Bool? = nil)
    /// A note acpmux wrote into the chat (a compaction, a move to the fallback harness, a policy
    /// the harness cannot keep, a host's line): one quiet line where it happened (``AgentNotice``).
    case notice(AgentNotice)
    /// `permission_request` / `_acpmux/permission_pending` that is a tool permission.
    case permissionRequest(ACPPermissionRequest)
    /// A permission request that maps to a question (AskUserQuestion, Codex user input).
    case question(AgentQuestion)
    /// `permission_decision`: the prompt was resolved (here or by another client).
    /// `answers`: a question's answers as the owner recorded them (harness-shaped).
    case permissionDecision(permissionId: String, optionId: String?, answers: AgentQuestionJSON? = nil)
    case questionAnswered(questionId: String, answer: AgentQuestionAnswer)
    /// acpmux's sudo card (`elevation_request`, hub/elevation.rs): the agent asks to run one
    /// command as root on the Mac.
    case elevationRequest(AgentElevationAsk)
    /// `elevation_decision`: the card was answered (here, on the Mac) or closed.
    case elevationDecision(id: String)
    /// The history a chat opened on leaves out older records (the attach's cap): its first
    /// turn is not where the session started.
    case earlierHistory(Bool)
    /// Older history read as the reader scrolled up (``AgentSessionSource/loadEarlierHistory()``):
    /// whole turns, oldest first, all older than what the chat shows. `hasEarlier`: older records
    /// are still on the Mac. An empty page is a read that failed or found no prompt yet.
    case earlierPage([AgentSessionEvent], hasEarlier: Bool)
    /// A reattach after a long time away read the newest records first (tail-first): the
    /// records between what the chat already had and them are still on the Mac. Sent in the
    /// reattach's batch just before the newest records, whose first turn is `beforeTurnID`.
    case gapOpened(beforeTurnID: String)
    /// Records of that gap, oldest first, read in the background after the newest ones
    /// showed: they go in before `beforeTurnID`, continuing the turn the chat had last.
    /// `done`: the gap is filled.
    case gapPage([AgentSessionEvent], done: Bool)
    /// An older turn longer than a page shows from its prompt and its newest records: the records
    /// between are not read yet (``AgentTurn/missingSteps``). Its opened fold draws a loading row
    /// for them, which asks for them (``AgentSessionSource/loadMissingSteps(turnID:_:)``).
    case turnMissing(turnId: String, MissingSteps)
    /// The turn `turnId` read again with more of its records, every one from its prompt on, in
    /// order: it replaces the turn shown. `missing`: what of it is still not read (nil: all of it is).
    case turnRebuilt(turnId: String, events: [AgentSessionEvent], missing: MissingSteps?)
    /// The chat's first turns, read ahead from the start of the log while older history is still
    /// on the Mac (``AgentSessionSource/loadFirstPage()``): whole turns, oldest first, with turns
    /// still on the Mac between them and the oldest the chat holds. Empty: there is none any more.
    case firstPage([AgentSessionEvent])
    /// The turns after the first page (or after the last such page), read forward as the reader
    /// scrolls down from it (``AgentSessionSource/loadAfterFirstPage()``). `done`: they reach
    /// the oldest turn the chat held, nothing is left between. `failed`: the read did not land.
    case forwardPage([AgentSessionEvent], done: Bool, failed: Bool)
    /// Whether the source is still reading the chat's history from the Mac (true) or has caught
    /// up with it (false). While it reads, the chat shows what it already has (kept rows) or a
    /// loading state, never the empty new-chat screen (``AgentChatStore/isLoadingHistory``).
    case historyLoading(Bool)
    /// The source's read of the chat from the Mac is failing on a link that is up (the words to
    /// say), or is not failing any more (nil: it caught up, or the link dropped and the
    /// connection's own line speaks). A state the source takes back, unlike ``clientError(_:)``,
    /// which answers something the person did and stays until they dismiss it or send again.
    case loadFailed(String?)
    case modelsAvailable([ACPModelInfo], current: String?)
    case modesAvailable([ACPMode], current: String?)
    /// The provider accounts available to this chat and the route currently in force.
    case accountsAvailable([AgentAccountChoice])
    /// The account picked keeps its sessions apart from this chat's, so the chat goes on in a fork
    /// (its acpmux session id) on that account, as the Mac's pane does.
    case continuedInFork(String)
    /// A chat that has not started yet (an agent tab no one sent a message in): its picker shows
    /// the Mac's choices for `harness` (the acpmux harness id the first message starts), from the
    /// models, modes and options events that follow. `loading`: the Mac has not answered yet, so
    /// the picker shows it loads; `harness` nil and not loading: the Mac offers none.
    case newChatPicker(harness: String?, loading: Bool)
    /// Every agent the chat's Mac lists (`_acpmux/harnesses` with its models), in its order: the
    /// composer's picker offers the others below the chat's own, as the Mac's lists every harness.
    case harnessChoices([AgentHarnessChoice])
    /// A chat that has not started yet whose first message the phone starts
    /// (``AgentClientIntent/setFolder(_:)``): the folder on the Mac it starts in, which the composer's
    /// folder chip shows and may change. nil: the chat's folder is fixed (started, or a source
    /// that can't choose one).
    case newChatFolder(String?)
    case status(AgentSessionSummary.Status)
    /// A call the source made for the person failed (refused allow, trust gate, link down).
    case clientError(String)
    /// The phone is starting the chat's session itself (an agent tab the Mac never sent a
    /// message in): the turn `turnId` shows `label` ("Starting Claude…", "Waiting for <Mac>…")
    /// in place of "Working" until the session runs it; nil clears it.
    case startState(turnId: String, label: String?)
    /// The phone's start of the chat ended without a session: its opening turn `turnId` and the
    /// queued `promptIDs` leave the transcript, never having run, so the ``promptNotSent`` that
    /// follow give each draft back to the composer.
    case startWithdrawn(turnId: String, promptIDs: [String])
    /// A prompt that never reached the agent (an attachment upload failed, the
    /// link was down): the composer gets the draft back with the reason.
    /// `promptID` is the prompt's acpmux id: sent again with it, the Mac runs it at most once.
    case promptNotSent(text: String, attachments: [AgentAttachment], promptID: String, reason: String)
    /// `_meta.acpmux.subagents`: a subagent started or changed state.
    case subagent(AgentSubagentChange)
    /// An update from a subagent's own session (`_meta.acpmux.subagent`).
    case subagentUpdate(subagentID: String, ACPSessionUpdate)
    /// Several records applied as one change (a replayed history), so no
    /// half-replayed state (a past turn still "Working") is ever on screen.
    case batch([AgentSessionEvent])
    /// One live record's events applied as one change, so no frame draws between them: a prompt
    /// that is not the person's (a background command's end, another agent's message) never shows
    /// as their bubble before its line or card. Unlike ``batch``, it arrives live, not replayed.
    case together([AgentSessionEvent])
}

/// A person's action in the chat, encoded by the source into acpmux calls:
/// `session/prompt`, `session/cancel`, `_acpmux/permission_respond`, `session/set_model` (and Retry with another model),
/// `session/set_mode`, `session/set_config_option`, `_acpmux/queue_remove`, `_acpmux/queue_edit`.
public enum AgentClientIntent: Hashable, Sendable {
    /// `promptID`: `_meta.acpmux.promptId`, which acpmux runs once; `resend`: the same prompt
    /// sent again after its reply was lost (acpmux also looks for the id in the session log).
    case prompt(text: String, attachments: [AgentAttachment], steer: Bool, promptID: String, resend: Bool)
    case retryFailedTurn
    case cancel
    case respondPermission(permissionId: String, optionId: String?)
    /// The sudo card's answer: Approve with the password (signed with the approval key), or Deny
    /// (`password` nil). `_acpmux/secret_submit`.
    case answerElevation(AgentElevationAsk, password: AgentSecretText?)
    case answerQuestion(questionId: String, answer: AgentQuestionAnswer)
    case setModel(String)
    /// Select a provider route for this chat. `nil` returns the chat to its default route.
    /// `stopWork`: the person confirmed that the running turn and background work stop, so the
    /// switch is made now; else it waits for the turn.
    case setAccount(String?, stopWork: Bool)
    /// Another agent's model picked in a chat that has not started (the Mac's picker lists every
    /// harness, `ComposerPickers.tsx`): the first message starts agent `harness` on `model` (nil:
    /// its own start model). A started chat never gets it: its picker opens a new chat on that
    /// agent instead, as the Mac's `chat.new {harness}`.
    case setHarness(String, model: String?)
    /// Retry with another model (the Mac's turn menu, cx-ncc.62): `session/set_model`, then
    /// the prompt again, with its attachments, under `promptID`. A refused model sends nothing
    /// (the chat says why).
    case retryWithModel(model: String, text: String, attachments: [AgentAttachment], promptID: String)
    case setMode(String)
    case setConfigOption(id: String, value: String)
    /// The folder on the Mac a chat that has not started starts in (the composer's folder chip
    /// before the first message): the tab's `agent-session-start {cwd}`. A started chat ignores it.
    case setFolder(String)
    case removeQueued(promptId: String)
    /// Edit queued prompt: `_acpmux/queue_edit {op: update, text}`.
    case editQueued(promptId: String, text: String)
    /// Send now: `_acpmux/queue_edit {op: send_now}`.
    case sendQueuedNow(promptId: String)
    /// Move up / Move down: `_acpmux/queue_edit {op: move, index}` (0 is next).
    case moveQueued(promptId: String, index: Int)
    /// Resume a paused queue (the Mac's Resume over its queue): `_acpmux/queue_edit {op: resume}`.
    case resumeQueue
}

public struct AgentAttachment: Hashable, Sendable, Codable, Identifiable {
    public enum Kind: Hashable, Sendable, Codable { case image, file }

    public var id: String
    public var kind: Kind
    public var name: String
    public var data: Data?
    /// A picked file too large to hold in memory: streamed from here at send.
    public var fileURL: URL?
    /// The file's size when its bytes are not held (`fileURL`).
    public var byteCount: Int?
    /// A video file's length, size and the frames the agent sees with its link (the Mac's
    /// video chips, webviews composer/videoPrompt.ts); nil for any other file, or a video whose
    /// frames could not be read (it goes as its link alone, as on the Mac).
    public var video: AgentVideo?
    /// The file's path on the Mac, for a file a recorded prompt links (a video the Mac or an
    /// earlier launch sent): its preview reads it over the link's `file-preview` service.
    public var macPath: String?
    /// acpmux's id of a recorded video's poster, its first frame image (`_acpmux/attachment`).
    public var posterID: String?

    public init(id: String = UUID().uuidString, kind: Kind, name: String, data: Data? = nil,
                fileURL: URL? = nil, byteCount: Int? = nil, video: AgentVideo? = nil,
                macPath: String? = nil, posterID: String? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.data = data
        self.fileURL = fileURL
        self.byteCount = byteCount
        self.video = video
        self.macPath = macPath
        self.posterID = posterID
    }

    /// A PDF, by its name: the Mac sends one up to `maxDocumentBytes` as a `document` block
    /// the model reads, a larger one as a link to its copy (webviews attachments.ts).
    public var isPDF: Bool { kind == .file && (name as NSString).pathExtension.lowercased() == "pdf" }
    /// The most PDF bytes that go inline as a `document` block (webviews attachments.ts
    /// `MAX_DOCUMENT_BYTES`): its base64 stays under acpmux's one-message bound.
    public static let maxDocumentBytes = 10 << 20

    /// The image MIME type from the data's signature (nil: not an image an
    /// agent accepts; the composer re-encodes others as JPEG).
    public var imageMIMEType: String? {
        guard kind == .image, let data, data.count >= 12 else { return nil }
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if bytes.starts(with: [0x52, 0x49, 0x46, 0x46]), bytes[8...11] == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        return nil
    }

    /// Whether the composer sends this to the Mac as it is added (``AttachmentUploads``): a file
    /// or a video, which the prompt links by its path there. An image goes inside the prompt, and
    /// a PDF small enough to go inline is read at send; a file already on the Mac goes as its link.
    public var uploadsWhenAdded: Bool {
        guard macPath == nil, imageMIMEType == nil, data != nil || fileURL != nil else { return false }
        if kind == .image { return false }
        if isPDF, (data?.count ?? byteCount ?? .max) <= Self.maxDocumentBytes { return false }
        return true
    }

    /// What ``uploadsWhenAdded`` sends.
    public var uploadPayload: LinkUpload.Payload? {
        if let data { return .data(data) }
        if let fileURL { return .file(fileURL) }
        return nil
    }

    /// The attachment as a preview reads it (composer and sent message alike).
    public var localFile: LocalFile { LocalFile(id: id, name: name, data: data, isImage: kind == .image, fileURL: fileURL) }

    /// The id prefix of an image a recorded prompt names (acpmux's `images[].id`, its bytes' hash).
    public static let recordedImagePrefix = "acpmux-image:"

    /// An image the Mac's record of a prompt names, without its bytes.
    /// `index`: its place in the prompt (the same image twice keeps two identities).
    public static func recordedImage(id: String, name: String?, index: Int = 0) -> AgentAttachment {
        AgentAttachment(id: recordedImagePrefix + id + (index > 0 ? "#\(index)" : ""), kind: .image, name: name ?? "Photo", data: nil)
    }

    /// acpmux's id of a recorded image (nil for one this phone holds), without the
    /// `#n` that keeps two copies of one image in a prompt apart.
    public var recordedImageID: String? {
        guard id.hasPrefix(Self.recordedImagePrefix) else { return nil }
        let rest = id.dropFirst(Self.recordedImagePrefix.count)
        return String(rest.split(separator: "#", maxSplits: 1).first ?? rest)
    }
}

/// The data side of an agent chat. The mock streams a scripted session offline;
/// the link-backed source (later) speaks acpmux over the `acpmux` link service.
@MainActor
public protocol AgentSessionSource: AnyObject {
    var summary: AgentSessionSummary { get }
    /// The Mac's session this source reads and sends to; nil for one that has none (not started, a mock).
    var boundSessionID: String? { get }
    /// Every record from the start of the session (history replay), then live records.
    func events() -> AsyncStream<AgentSessionEvent>
    /// ``events()`` for a reader that applies what the source already holds before the run loop
    /// draws again: `held` is what the stream's first batch would carry, and `later` is
    /// everything after it. A store that read the held batch from the stream got it a main-queue
    /// turn later, because each read of an `AsyncStream` leaves the main actor and comes back,
    /// so a reopened chat's first frame could draw "Loading chat…" over turns the source held
    /// (T54: in 2 of 3 runs alone). Sources that hold nothing at open keep the default.
    func openEvents() -> (held: [AgentSessionEvent], later: AsyncStream<AgentSessionEvent>)
    func send(_ intent: AgentClientIntent)

    // ACP parity (web UI acpmux/checkpoints and acpmux/handoff). Sources
    // without a feature throw `AgentFeatureUnavailable` with the reason.

    /// Whether `checkpoints()` and `restore(_:)` work for this session. The
    /// chat shows Checkpoints only when they do.
    var supportsCheckpoints: Bool { get }
    /// Repository checkpoints around this session's turns, newest first.
    func checkpoints() async throws -> [AgentCheckpoint]
    /// Restores the working tree to `checkpoint`; returns a one-line summary.
    func restore(_ checkpoint: AgentCheckpoint) async throws -> String
    /// The chat's session status (`/status`, the Mac's Session status card): acpmux's own
    /// detail of the session, as labeled fields.
    func sessionStatus() async throws -> AgentSessionStatus
    /// Harnesses this session can continue in.
    func handoffTargets() async throws -> [AgentHandoffTarget]
    /// Prepares (or returns the existing) continuation to `target`.
    func prepareHandoff(to target: AgentHandoffTarget) async throws -> AgentHandoffDraft
    /// Sends the reviewed capsule and starts the target session.
    func startHandoff(_ draft: AgentHandoffDraft) async throws -> AgentHandoffReceipt
    func discardHandoff(_ draft: AgentHandoffDraft) async
    /// Loads the session's referenced files for the artifacts browser.
    var artifactSource: any ArtifactSource { get }
    /// Sends a composer attachment to the Mac as soon as it is added (the chip's progress ring),
    /// returning its path there, which the prompt then links. nil: the source uploads a prompt's
    /// files when it is sent (a chat not started yet, a mock), and the chips show no progress.
    var attachmentUploader: AttachmentUploads.Uploader? { get }
    /// The bytes of an attachment a recorded prompt names but this phone does not hold (an
    /// image another device or an earlier launch sent), or nil when the source can't read it.
    func attachmentData(_ attachment: AgentAttachment) async -> Data?
    /// The whole record of a tool call output the Mac sent cut (``ACPToolOutputCut``), as the
    /// update it made, or nil when the source can't read it (the person opens it again to retry).
    func fullToolOutput(_ cut: ACPToolOutputCut) async -> ACPToolCallUpdate?
    /// The source reads the chat's history before its first records arrive (a chat that exists
    /// on the Mac): the chat opens on a loading state until ``AgentSessionEvent/historyLoading(_:)``
    /// says it caught up, instead of the empty new-chat screen. Sources that hold the whole
    /// history at once (mocks, an unbound tab) return false.
    var loadsHistory: Bool { get }
    /// The Mac is starting this chat now (a workspace this phone is creating): its loading
    /// state says "Starting <agent>…", not "Loading chat…".
    var isStarting: Bool { get }
    /// This phone is sending the chat's first message (New Task): until it shows in the
    /// transcript, the chat is still starting, never the empty new-chat prompt. Observable.
    var awaitsFirstPrompt: Bool { get }
    /// The source can't reach its Mac now (a dropped link): a chat still loading says it is
    /// connecting, not starting. Observable.
    var isOffline: Bool { get }
    /// The chat reached the oldest turn it shows: read the page before it, delivered as
    /// ``AgentSessionEvent/earlierPage(_:hasEarlier:)``. Sources that hold the whole history do nothing.
    func loadEarlierHistory()
    /// The opened fold of turn `turnID` shows its loading row: read the records it is missing,
    /// newest first, delivered as ``AgentSessionEvent/turnRebuilt(turnId:events:missing:)`` as
    /// they come. Asked again while it is on screen; a read already on its way is not asked twice.
    func loadMissingSteps(turnID: String, _ missing: MissingSteps)
    /// Read the chat's first page ahead, once, while older history is still on the Mac: delivered
    /// as ``AgentSessionEvent/firstPage(_:)`` (or as the last older page when it reaches the
    /// turns held). Sources that hold the whole history do nothing.
    func loadFirstPage()
    /// Whether the source reads a first page (``loadFirstPage()``). Jump to top no longer uses it:
    /// it goes to the oldest turn this phone holds, never to turns still on the Mac.
    var readsFirstPage: Bool { get }
    /// The reader is on the first page and nears its end: read the turns after it, delivered as
    /// ``AgentSessionEvent/forwardPage(_:done:failed:)``.
    func loadAfterFirstPage()
    /// The reader left the first page before its turns met the ones held.
    func leaveFirstPage()
    /// How much of the chat the Mac still has before the oldest turn this phone has read, as a
    /// share of what it has read (records not read over records read; nil: not known, or none).
    /// A list as long as the whole chat keeps room for those turns by it (`ChatListLength`).
    var earlierShare: Double? { get }

    // Chat polish parity (the Mac's copy rows, Session Info, bookmarks, permissions, Event
    // Inspector and Replay Conversation). Sources without one throw `AgentFeatureUnavailable`.

    /// The chat's identity and status as the Mac's acpmux reports it (`_acpmux/info`).
    func sessionDetails() async throws -> AgentSessionDetails
    /// The record seqs the chat's bookmarks and pins mark (`_acpmux/bookmark_get`).
    func bookmarks() async throws -> [Int]
    /// Marks or unmarks one prompt (`user_message`) or answer (`turn_result`) record
    /// (`_acpmux/bookmark_set`); returns every mark after the change.
    func setBookmark(seq: Int, bookmarked: Bool) async throws -> [Int]
    /// Whether the chat holds a lasting Allow for This Chat (`_acpmux/permission_groups`).
    func chatPermissions() async throws -> AgentChatPermissions
    /// Revoke Chat Permission (`_acpmux/permission_chat_revoke`).
    func revokeChatPermission() async throws
    /// Refresh Permissions: reads the open asks again from the Mac.
    func refreshPermissions()
    /// The raw records this phone received for the chat (the Event Inspector), when kept.
    var eventJournal: AgentEventJournal? { get }
    /// The chat's recorded transcript, for Replay Conversation.
    func replayRecording() async throws -> AgentReplayRecording
    /// A chat that only shows (a replay): no marks, no retries.
    var isReadOnly: Bool { get }
    /// The person reads the chat now (on screen, app active, at its newest row): the source tells
    /// its Mac they saw it through its newest record, so the Mac draws no "new since" line for it.
    /// Called again as records arrive while they read. Sources with no Mac do nothing.
    func markSeen()
    /// The person stopped reading the chat: a read the source still owes its Mac (the link was
    /// down) is not sent later.
    func stoppedReading()
}

extension AgentSessionSource {
    public var boundSessionID: String? { nil }
    public var attachmentUploader: AttachmentUploads.Uploader? { nil }
    public func openEvents() -> (held: [AgentSessionEvent], later: AsyncStream<AgentSessionEvent>) { ([], events()) }
    public func attachmentData(_ attachment: AgentAttachment) async -> Data? { nil }
    public func fullToolOutput(_ cut: ACPToolOutputCut) async -> ACPToolCallUpdate? { nil }
    public func loadEarlierHistory() {}
    public func loadMissingSteps(turnID: String, _ missing: MissingSteps) {}
    public func loadFirstPage() {}
    public var readsFirstPage: Bool { false }
    public func loadAfterFirstPage() {}
    public func leaveFirstPage() {}
    public var earlierShare: Double? { nil }
    public func markSeen() {}
    public func stoppedReading() {}
    public var loadsHistory: Bool { false }
    public var isStarting: Bool { false }
    public var awaitsFirstPrompt: Bool { false }
    public var isOffline: Bool { false }
}

extension AgentSessionSource {
    /// Off unless a source lists and restores checkpoints itself (the phone
    /// link does not carry them yet).
    public var supportsCheckpoints: Bool { false }

    public func checkpoints() async throws -> [AgentCheckpoint] {
        throw AgentFeatureUnavailable("This session has no checkpoints.")
    }

    public func restore(_ checkpoint: AgentCheckpoint) async throws -> String {
        throw AgentFeatureUnavailable("This session can't restore checkpoints.")
    }

    public func sessionStatus() async throws -> AgentSessionStatus {
        throw AgentFeatureUnavailable("Status is unavailable for this chat.")
    }

    public func handoffTargets() async throws -> [AgentHandoffTarget] {
        throw AgentFeatureUnavailable("This session can't continue in another agent.")
    }

    public func prepareHandoff(to target: AgentHandoffTarget) async throws -> AgentHandoffDraft {
        throw AgentFeatureUnavailable("This session can't continue in another agent.")
    }

    public func startHandoff(_ draft: AgentHandoffDraft) async throws -> AgentHandoffReceipt {
        throw AgentFeatureUnavailable("This session can't continue in another agent.")
    }

    public func discardHandoff(_ draft: AgentHandoffDraft) async {}

    /// Sources without their own files say so; never sample files.
    public var artifactSource: any ArtifactSource { UnavailableArtifactSource() }
}

/// An agent tab with no session behind it: no Mac is linked (or this build
/// has no mock data). It says so instead of streaming a made-up session.
@MainActor
public final class DisconnectedAgentSource: AgentSessionSource {
    public let summary: AgentSessionSummary
    private var continuations: [AsyncStream<AgentSessionEvent>.Continuation] = []

    public init(summary: AgentSessionSummary) {
        self.summary = summary
    }

    public var message: String {
        "\(summary.agentName) is on \(summary.macName). Connect to it to see this chat."
    }

    public func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
        continuation.yield(.clientError(message))
        continuations.append(continuation)
        return stream
    }

    /// Nothing to send to: return prompts to the composer instead of dropping them.
    public func send(_ intent: AgentClientIntent) {
        let event: AgentSessionEvent
        switch intent {
        case .prompt(let text, let attachments, _, let promptID, _):
            event = .promptNotSent(text: text, attachments: attachments, promptID: promptID,
                                   reason: "Mac offline. Not sent.")
        default:
            event = .clientError(message)
        }
        for continuation in continuations { continuation.yield(event) }
    }
}

/// The chat of a workspace this phone is still creating (New Task, New Agent Chat): the Mac is
/// starting its session, so the chat says "Starting <agent>…" (``isStarting``) and holds its
/// composer's sends with why, until the workspace is listed and its real source replaces this.
@MainActor
public final class StartingAgentSource: AgentSessionSource {
    public let summary: AgentSessionSummary
    private var continuations: [AsyncStream<AgentSessionEvent>.Continuation] = []

    public init(summary: AgentSessionSummary) {
        self.summary = summary
    }

    /// Replaced by the chat's real source once its workspace is listed: its readers end.
    isolated deinit {
        for continuation in continuations { continuation.finish() }
    }

    public var loadsHistory: Bool { true }
    public var isStarting: Bool { true }

    public func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
        continuations.append(continuation)
        return stream
    }

    public func send(_ intent: AgentClientIntent) {
        let reason = summary.harness.isEmpty ? "The chat is still starting. Send again in a moment."
            : "\(summary.agentName) is still starting. Send again in a moment."
        let event: AgentSessionEvent
        if case .prompt(let text, let attachments, _, let promptID, _) = intent {
            event = .promptNotSent(text: text, attachments: attachments, promptID: promptID, reason: reason)
        } else {
            event = .clientError(reason)
        }
        for continuation in continuations { continuation.yield(event) }
    }
}

/// A chat this phone opened before its Mac made it (a pick in the paged strip's New Tab menu): a
/// new chat, ready to type. A prompt sent now waits in the chat's queue and goes to the Mac's chat
/// once it exists (`onPrompt` hands it over; the screen sends it there). If the Mac does not make
/// the chat, the waiting prompts come back to the composer with the Mac's reason
/// (``giveBack(reason:)``), as a failed start on the Mac's New Tab page keeps its draft: never a
/// queue that waits for good (I17).
///
/// Its composer's picker shows the Mac's choices for the chat's harness at once (`picker`, the
/// same read as an unbound tab's, ``NewChatPicker``); its picks go to the Mac's chat before the
/// waiting prompts (``NewChatPicker/pickIntents``).
@MainActor
public final class PendingTabAgentSource: AgentSessionSource {
    public let summary: AgentSessionSummary
    /// A prompt sent before the Mac's chat exists.
    public var onPrompt: (@MainActor (_ text: String, _ attachments: [AgentAttachment]) -> Void)?
    /// The composer's picker with the Mac's choices, when the app can read them.
    public let picker: NewChatPicker?
    private var continuations: [AsyncStream<AgentSessionEvent>.Continuation] = []
    private var queued = 0
    /// The prompts waiting for the Mac's chat, in order.
    private var held: [(text: String, attachments: [AgentAttachment], promptID: String)] = []

    public init(summary: AgentSessionSummary, picker: NewChatPicker? = nil) {
        self.summary = summary
        self.picker = picker
        picker?.onChange = { [weak self] events in self?.emit(.batch(events)) }
    }

    isolated deinit {
        for continuation in continuations { continuation.finish() }
    }

    /// Nothing to load: the chat is new.
    public var loadsHistory: Bool { false }
    public var isStarting: Bool { false }

    public func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
        continuations.append(continuation)
        picker?.start()
        if let events = picker?.events { continuation.yield(.batch(events)) }
        return stream
    }

    private func emit(_ event: AgentSessionEvent) {
        for continuation in continuations { continuation.yield(event) }
    }

    public func send(_ intent: AgentClientIntent) {
        if picker?.pick(intent) == true { return }
        guard case .prompt(let text, let attachments, _, let promptID, _) = intent else { return }
        held.append((text, attachments, promptID))
        let event = AgentSessionEvent.queued(text: text, promptId: promptID, position: queued)
        queued += 1
        for continuation in continuations { continuation.yield(event) }
        onPrompt?(text, attachments)
    }

    /// The Mac did not make the chat: each waiting prompt leaves the queue and comes back to the
    /// composer, with `reason` on the chat's one line over it (Send asks again).
    public func giveBack(reason: String) {
        let prompts = held
        held = []
        queued = 0
        for prompt in prompts {
            // The chat takes a queued prompt for one its Mac has, and ignores a "not sent" for it.
            // This one never left the phone: it comes back under a new id.
            let again = UUID().uuidString.lowercased()
            for continuation in continuations {
                continuation.yield(.dequeued(promptId: prompt.promptID))
                continuation.yield(.promptNotSent(text: prompt.text, attachments: prompt.attachments,
                                                  promptID: again, reason: reason))
            }
        }
    }
}

/// An agent's ask to run one command as root (acpmux `elevation_request`): the exact argv sudo
/// runs, the agent's reason, the machine, the time limit, and the nonce and daemon run the phone
/// signs its Approve over (acpmux `Hub::card_answer_signed`).
public struct AgentElevationAsk: Hashable, Sendable, Identifiable {
    public let id: String
    public let argv: [String]
    public let reason: String
    public let host: String
    public let timeoutSecs: Int?
    public let nonce: String
    public let instance: String

    public init(id: String, argv: [String], reason: String, host: String, timeoutSecs: Int?, nonce: String, instance: String) {
        self.id = id
        self.argv = argv
        self.reason = reason
        self.host = host
        self.timeoutSecs = timeoutSecs
        self.nonce = nonce
        self.instance = instance
    }

    /// The command as the person reads it: `sudo` and each argument, quoted when it holds a space
    /// or a shell character (sudo gets the argv; no shell runs).
    public var commandLine: String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-")
        let quoted = argv.map { arg in
            !arg.isEmpty && arg.unicodeScalars.allSatisfy(plain.contains)
                ? arg : "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return (["sudo"] + quoted).joined(separator: " ")
    }
}

/// A password on its way to acpmux: it never prints, so no log, crash report or debug
/// description of an intent holds it.
public struct AgentSecretText: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let value: String
    public init(_ value: String) { self.value = value }
    public var description: String { "(secret)" }
    public var debugDescription: String { "(secret)" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
