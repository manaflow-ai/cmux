public import Foundation
import CmuxNextCompat

/// The host's record of the user's last real gesture in a pane (a key or mouse event in its web
/// view, or a native action such as a permission shortcut). Each gesture gives three single-use
/// credits: one GRANT (a frame that grants something, ``AcpmuxPaneMethods/needsGesture(_:options:)``,
/// ``consume()``), one SCOPE-ADD (one attach of a session that is not yet the pane's,
/// ``consumeScope()``) and one UPLOAD (one batch of files the person pasted, dropped or chose,
/// ``consumeUpload()``). Using one leaves the others. A gesture older than ``lifetime`` is gone (it
/// covers a prompt held while a harness starts). Page script cannot set it.
@MainActor public final class AgentPaneUserGestures {
    public static let lifetime: TimeInterval = 30
    private var last: TimeInterval?
    /// The same gesture's scope-add credit.
    private var lastScope: TimeInterval?
    /// The same gesture's upload credit: one Enter pays for its send and for the upload of a file
    /// pasted just before, which begins only once the host answered where the paste's files are
    /// (Leo, 2026-11-06: the send held for that file came back "Not sent: it needs your own key
    /// press or click."). Only the person's own gesture gives it; posted input never does.
    private var lastUpload: TimeInterval?
    private let now: @MainActor () -> TimeInterval

    public init(now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// A real user event reached the pane. `click`: a click on the page or the native permission
    /// shortcut, the only gestures that may answer a permission prompt (``hasFreshAnswerGesture``).
    /// `press`: a Return, keypad Enter or Space press (Space activates the focused Send button), or a mouse click, on the
    /// page itself (``AgentPaneView/judge(_:eventWindow:)``): the only gestures Set Up takes (``consumeFreshGesture()``).
    /// Any other gesture (another key, a native menu choice or shortcut) ends the last one.
    public func record(click: Bool = false, press: Bool = false) {
        questionReturn = nil
        startPicks = nil
        last = now()
        lastScope = last
        lastUpload = last
        lastPress = press ? last : nil
        if click { lastClick = last }
    }

    /// Input reached the page, the person's or another process's (``AgentPaneView/judge(_:eventWindow:)``): it ends the
    /// Return witness and the Set Up press, which only the person's own next Return or click renews (``record(click:press:)``).
    func pageInput() {
        questionReturn = nil
        lastPress = nil
    }

    /// A key repeat reached the page (the person's held key, or another process's posted repeat): it is
    /// no press of its own, so it ends the Set Up press, and only that (``consumeFreshGesture()``).
    func repeatedKey() { lastPress = nil }

    /// The person's last Return or Space press or click in the pane, when no other key, click or posted input came after it, for
    /// an action that needs one from just now (``consumeFreshGesture()``).
    private var lastPress: TimeInterval?

    /// Spends the person's Return or Space press or click from just now (within ``answerWindow``) for one action that opens app
    /// UI by itself (Set Up Computer Use from a held `@computer-use` send): true once per gesture, only while the
    /// gesture's grant credit is unspent, and only when it is the pane's last input (review round 3 of #48024: bound to
    /// the physical event that sent or clicked). Not the generic credit, which any key press leaves for half a minute, so
    /// a deferred page request cannot wait for unrelated typing and spend it; not another key, so typing cannot either.
    func consumeFreshGesture() -> Bool {
        guard let lastPress, now() - lastPress <= Self.answerWindow else { return false }
        self.lastPress = nil
        return consume()
    }

    /// How old the person's click may be when a permission answer uses it (cx-ocdz).
    public static let answerWindow: TimeInterval = 1.5
    private var lastClick: TimeInterval?
    /// A real person pick in a native context menu (`WebContextMenu`): lets a menu action such as
    /// "Dictate with ChatGPT" hand off within ``answerWindow`` without granting permission-answer
    /// credit (``hasFreshAnswerGesture`` stays click-only).
    private var lastMenuPick: TimeInterval?
    /// A distinct native witness for one nonrepeating Chromium Return. New page input revokes
    /// it, including posted input; repeats of a held key do not create or revoke a witness.
    /// No generic gesture uptime can manufacture this.
    private var questionReturn: UUID?

    func recordQuestionReturn(_ isPersonReturn: Bool) {
        questionReturn = isPersonReturn ? UUID() : nil
    }

    var questionReturnWitness: UUID? { questionReturn }

    func consumeQuestionReturn(_ witness: UUID) -> Bool {
        guard questionReturn == witness else { return false }
        questionReturn = nil
        // The key cannot also send a prompt or another granting frame.
        last = nil
        return true
    }

    /// Whether the person clicked in the pane (or pressed the permission shortcut) just now: an
    /// Allow needs that, not a gesture left by typing, so a click another process posts on Allow
    /// while the person types cannot spend the person's keystroke.
    public var hasFreshAnswerGesture: Bool { lastClick.map { now() - $0 <= Self.answerWindow } ?? false }

    /// Records a real person choice from a native context menu: grants standard gesture credits
    /// plus a fresh menu-pick credit for dictation hand-off, without granting permission-answer
    /// credit (`lastClick`).
    public func recordMenuPick() {
        record(click: false)
        lastMenuPick = last
    }

    /// Spends the person's fresh click for one answer in another chat (``AgentPaneAskAnswer``):
    /// true once per click, and it takes the click with the grant, so typing after the click (which
    /// records a new grant) cannot let the same click answer again.
    func consumeAnswerClick() -> Bool {
        guard hasFreshAnswerGesture else { return false }
        lastClick = nil
        return consume()
    }

    /// Spends a fresh click on the mic or a fresh native context-menu pick for one dictation
    /// hand-off (`dictation.handoff`).
    func consumeHandoffGesture() -> Bool {
        if hasFreshAnswerGesture {
            lastClick = nil
            lastMenuPick = nil
            return consume()
        }
        guard let lastMenuPick, now() - lastMenuPick <= Self.answerWindow else { return false }
        self.lastMenuPick = nil
        return consume()
    }

    /// Uses the gesture: true once per recorded gesture, false when there is none or it expired.
    public func consume() -> Bool {
        guard let last else { return false }
        self.last = nil
        // A normal granting frame (including a reserved ticket) wins the
        // person's one grant credit. It must also revoke a Return witness
        // captured by Chromium, so the same physical key cannot authorize a
        // second granting request when the two paths race.
        questionReturn = nil
        return now() - last <= Self.lifetime
    }

    /// A focus-changing presentation uses a recent event, like the shared page host.
    func consume(within seconds: TimeInterval) -> Bool {
        guard let last, now() - last <= seconds else { return false }
        return consume()
    }

    /// Uses the gesture for a prompt the person sent: true once per recorded gesture, however old.
    /// Only a send with no key press or click of the person's left is refused, never one for its
    /// age: on a loaded Mac the page's prompt reaches the host well past ``lifetime`` after the
    /// person's Enter (Leo's own typed messages came back "Not sent" at load ~200, 2026-10-29).
    public func consumeForSend() -> Bool {
        guard last != nil else { return false }
        last = nil
        // Sending a queued prompt is another granting use of the gesture.
        questionReturn = nil
        return true
    }

    public var isAvailable: Bool { last.map { now() - $0 <= Self.lifetime } ?? false }

    /// The clock gestures are timed on (the system uptime; tests set it): a credit a gesture left
    /// (``AgentPaneTransport/startCredit``) is timed on it too.
    var uptime: TimeInterval { now() }

    /// Uses the gesture's scope-add credit (one attach of a session that is not yet the pane's):
    /// true once per recorded gesture; the grant credit stays.
    public func consumeScope() -> Bool {
        guard let lastScope else { return false }
        self.lastScope = nil
        return now() - lastScope <= Self.lifetime
    }

    /// An upload credit alone, for files another app sent to the chat (``AgentPaneDroppedPaths/Kind/external``):
    /// the person's act there (the service, Open With, a Dock drop) is the gesture, and it grants
    /// nothing else.
    public func recordUpload() {
        lastUpload = now()
    }

    /// Uses the gesture's upload credit (one batch of the person's files, ``AgentPaneUpload``): true
    /// once per recorded gesture within ``lifetime``; the grant and scope-add credits stay.
    public func consumeUpload() -> Bool {
        guard let lastUpload else { return false }
        self.lastUpload = nil
        return now() - lastUpload <= Self.lifetime
    }

    /// The record for logs and the DEBUG `debug.agent_pane gesture_state` verb: whether a gesture
    /// is available, its age in seconds, and the outstanding tickets. Never a ticket value.
    public var debugState: (available: Bool, scopeAvailable: Bool, ageSeconds: Double?, tickets: Int) {
        (isAvailable, lastScope.map { now() - $0 <= Self.lifetime } ?? false, last.map { now() - $0 }, tickets.count)
    }

    /// ``debugState`` as one log field.
    public var debugDescription: String {
        let age = last.map { String(format: "%.3f", now() - $0) } ?? "none"
        return "gestureAvailable=\(isAvailable) scopeAvailable=\(debugState.scopeAvailable) gestureAge=\(age) tickets=\(tickets.count)"
    }

    // MARK: Computer use acting as the person (``AgentPaneActAsMe``)

    /// The grant posted gestures are judged by: the app's one (``AgentPaneShared/actAsMe``); nil grants nothing.
    public var actAsMe: AgentPaneActAsMe?
    /// The last key press or click another process posted in the pane, who posted it, and whether the
    /// grant was on then. A credit of its own: only ``consumePosted(for:)`` spends it, and only for a frame
    /// the grant covers (Send, Retry, Approve), so it never stands in for the person's ``consume()``.
    private var lastPosted: (at: TimeInterval, driver: AgentPaneActAsMe.Driver, granted: Bool, revocations: Int)?

    /// Another process posted a key press or click in the pane (``AgentPaneView/judge(_:eventWindow:)``).
    func recordPosted(driver: AgentPaneActAsMe.Driver) {
        guard let actAsMe else { return }
        lastPosted = (now(), driver, actAsMe.isOn, actAsMe.revocations)
    }

    /// Spends the posted gesture for a frame of `method`: true once per posted gesture made while the grant
    /// was on and is still on, not turned off in between, within ``lifetime``, and only for a method it
    /// covers. Each one is logged with its driver.
    func consumePosted(for method: String?) -> Bool {
        guard let method, let (holder, driver) = takePosted(for: method) else { return false }
        actAsMe?.recordLetThrough(method: method, holder: holder, driver: driver)
        return true
    }

    /// ``consumePosted(for:)`` without the log: the posted gesture's holder and driver, nil when it grants
    /// nothing. A reserved ticket logs only when its frame redeems it (``redeem(_:connection:pick:sessionId:)``).
    private func takePosted(for method: String?) -> (AgentPaneActAsMe.Holder, AgentPaneActAsMe.Driver)? {
        guard let posted = lastPosted, posted.granted, posted.revocations == actAsMe?.revocations,
              let method, let holder = actAsMe?.lets(method) else { return nil }
        lastPosted = nil
        guard now() - posted.at <= Self.lifetime else { return nil }
        return (holder, posted.driver)
    }

    /// A frame of `method` was refused for want of a gesture: when another process's posted input was
    /// behind a Send, Retry or Approve while the grant is off, the app's consent card asks the person
    /// (``AgentPaneActAsMe/askOnce()``). The card only asks; nothing is granted here.
    func noteRefused(_ method: String?) {
        guard lastPosted != nil, let method, AgentPaneActAsMe.covers.contains(method), let actAsMe, !actAsMe.isOn else { return }
        lastPosted = nil
        actAsMe.askOnce()
    }

    /// How long a reserved gesture waits for its frame (a pick held while a harness starts).
    public nonisolated static let ticketLifetime: TimeInterval = 60
    /// Cloud's platform reservation may take up to its 120-second lease window. The Send ticket
    /// spans that same window while the speculative machine allocation settles.
    public nonisolated static let cloudStartTicketLifetime: TimeInterval = 120
    /// How long a prompt held for the folder trust answer keeps its send's gesture.
    public nonisolated static let heldPromptLifetime: TimeInterval = 600
    /// The most prompt tickets older than the live gesture that one connection keeps. Fresh
    /// tickets are retained so a burst of real sends cannot lose its proof before the relay sees it.
    nonisolated static let promptTicketsKept = 8
    /// Bound tickets even when a page reserves and never sends them.
    nonisolated static let promptTicketsMax = 64
    /// The most permission answer tickets one connection keeps (one per ask,
    /// ``AgentPaneGestureIntent/slot``): a newer answer drops the oldest beyond this.
    nonisolated static let permissionTicketsKept = 8

    /// How long an upload that holds a send ticket may go without progress
    /// (``uploadProgressed(_:)``) before its hold ends and the ticket with it.
    public nonisolated static let uploadStallLimit: TimeInterval = 60

    struct Ticket {
        var connection: Int
        var intent: AgentPaneGestureIntent
        var at: TimeInterval
        /// Issue order (two rapid reservations can share a clock reading).
        var order = 0
        /// The uploads of this send in progress (``holdForUpload(_:upload:connection:sessionId:promptId:)``),
        /// each with its own last progress.
        var uploads: [String: TimeInterval] = [:]
        /// Uploads whose finish is in flight (``uploadFinishing(_:)``): the host awaits their Cloud or
        /// peer transfer, so no chunk reports progress and they do not stall out.
        var finishing: Set<String> = []
        /// While `uploads` is not empty: when the ticket's clock stopped.
        var stoppedAt: TimeInterval?
        /// A ticket another process's posted gesture paid for (``consumePosted(for:)``): the grant's
        /// ``AgentPaneActAsMe/revocations`` then. Turning the grant off voids it; nil for the person's own.
        var postedUnder: Int?
        /// Who posted that gesture, under which holder: logged as a let-through when the ticket is redeemed.
        var postedBy: (holder: AgentPaneActAsMe.Holder, driver: AgentPaneActAsMe.Driver)?

        /// Within its lifetime, not counting the time its uploads held it, and not one of them stalled.
        func isFresh(_ now: TimeInterval) -> Bool {
            guard let stoppedAt else { return now - at <= intent.lifetime }
            return stoppedAt - at <= intent.lifetime
                && uploads.allSatisfy { finishing.contains($0.key) || now - $0.value <= AgentPaneUserGestures.uploadStallLimit }
        }
    }

    private var tickets: [String: Ticket] = [:]
    private var issued = 0

    /// The picks one Send reserves together: a new chat's mode and each of its options (a Cloud chat's
    /// machine size beside its mode). Each is still one ticket for its exact pick.
    nonisolated static let startPickMethods: Set<String> = ["session/set_mode", "session/set_config_option"]
    /// What one Send of a new chat reserves together: its prompt's ticket beside its picks.
    nonisolated static let startMethods: Set<String> = startPickMethods.union(["session/prompt"])
    /// How long the gesture that paid for one part of a start (a pick's ticket, the prompt's ticket, the
    /// start's folder) pays for the same Send's other parts: as long as the gesture itself lasts
    /// (``lifetime``). The page asks for them in the one handler, but each is its own call to the app,
    /// and the start's `session/new` follows them: on a loaded Mac they arrived seconds apart, past the
    /// one second this was, and the chat came up with "Click the choice again to apply it." or its start
    /// was refused with "This folder is outside the folders this pane may use." It ends sooner with the
    /// person's next key press or click (``record(click:press:)``), with the start's prompt going out
    /// (``clearTicketsKeepingPrompts()``) and with its connection.
    nonisolated static let startPicksWindow: TimeInterval = 30
    /// The most pick tickets one gesture pays for.
    nonisolated static let startPicksMax = 8
    /// The gesture that last paid for a part of a start: its connection, when, and how many parts it paid for.
    private var startPicks: (connection: Int, at: TimeInterval, count: Int)?

    /// Whether the gesture that just paid for a part of a start on `connection` pays for one more.
    private func takeStartPick(connection: Int) -> Bool {
        guard let held = startPicks, held.connection == connection, now() - held.at <= Self.startPicksWindow,
              held.count < Self.startPicksMax else { return false }
        startPicks = (held.connection, held.at, held.count + 1)
        return true
    }

    /// The gesture a new chat's start needs for a folder outside the pane's roots (`session/new`): the person's
    /// own, or the one that just paid for the same Send's pick ticket on `connection` (``startPicksWindow``). A
    /// start that carries a mode reserves that ticket before the start goes out, which spent the one gesture
    /// and left the folder refused ("This folder is outside the folders this pane may use").
    /// In either order: the folder first leaves the same Send's picks paid for (``startPicksWindow``).
    func consumeForStart(connection: Int) -> Bool {
        if consume() {
            startPicks = (connection, now(), 1)
            return true
        }
        return takeStartPick(connection: connection)
    }

    /// The uploads whose send ticket ended while they held it (a newer send's ticket, a prompt that
    /// went out, the connection's end, a stall): the uploader cancels them. Finish and cancel
    /// (``releaseUpload(_:)``) are not reported.
    public var onUploadHoldsEnded: (@MainActor (_ uploads: Set<String>) -> Void)?

    /// Removes the tickets `drop` picks, and reports the uploads they held.
    private func dropTickets(where drop: (_ key: String, _ ticket: Ticket) -> Bool) {
        var ended = Set<String>()
        tickets = tickets.filter { entry in
            guard drop(entry.key, entry.value) else { return true }
            ended.formUnion(entry.value.uploads.keys)
            return false
        }
        if !ended.isEmpty { onUploadHoldsEnded?(ended) }
    }

    /// Binds the current gesture to one pick the page sends later (a pick held behind a harness
    /// switch) on `connection`: consumes the gesture and returns a single-use ticket, nil when
    /// there is none. One outstanding ticket per slot per connection (``AgentPaneGestureIntent/slot``):
    /// a new one revokes the older.
    public func reserve(connection: Int, intent: AgentPaneGestureIntent) -> String? {
        reserve(connection: connection, intent: intent, paid: false)
    }

    /// ``reserve(connection:intent:)``; `paid`: the person's gesture was already taken for this
    /// pick (a new chat's start credit, ``AgentPaneTransport/startCredit``). `personOnly`: a posted
    /// gesture never pays for it, whatever the grant. Module-only.
    func reserve(connection: Int, intent: AgentPaneGestureIntent, paid: Bool, personOnly: Bool = false) -> String? {
        var postedUnder: Int?
        var postedBy: (holder: AgentPaneActAsMe.Holder, driver: AgentPaneActAsMe.Driver)?
        // A part of a start (a pick, or the Send's prompt): one gesture pays for all of one Send's, in any order.
        let start = Self.startMethods.contains(intent.method)
        // A prompt's ticket takes a gesture however old (``consumeForSend()``): only a live one pays for more.
        let live = isAvailable
        if !paid, !(intent.method == "session/prompt" ? consumeForSend() : consume()) {
            if Self.startPickMethods.contains(intent.method), !personOnly, takeStartPick(connection: connection) {
                // One Send's other pick (``startPicksWindow``): the person's gesture paid for the first part.
            } else {
                guard !personOnly, let posted = takePosted(for: intent.method), let actAsMe else { return nil }
                postedUnder = actAsMe.revocations
                postedBy = posted
            }
        } else if !paid, start, live {
            startPicks = (connection, now(), 1)
        }
        let at = now()
        dropTickets { !$1.isFresh(at) || ($1.connection == connection && $1.intent.slot == intent.slot) }
        if intent.method == "session/prompt" {
            let prompts = tickets.filter { $0.value.connection == connection && $0.value.intent.method == intent.method }
            var excess = prompts.count - (Self.promptTicketsKept - 1)
            for old in prompts.filter({ at - $0.value.at > $0.value.intent.lifetime }).sorted(by: { $0.value.order < $1.value.order }) {
                guard excess > 0 else { break }
                dropTickets { key, _ in key == old.key }
                excess -= 1
            }
            let left = tickets.filter { $0.value.connection == connection && $0.value.intent.method == intent.method }
            for old in left.sorted(by: { $0.value.order < $1.value.order }).dropLast(Self.promptTicketsMax - 1) {
                dropTickets { key, _ in key == old.key }
            }
        } else if intent.method == "_acpmux/permission_respond" {
            let answers = tickets.filter { $0.value.connection == connection && $0.value.intent.method == intent.method }
            for old in answers.sorted(by: { $0.value.order < $1.value.order }).dropLast(Self.permissionTicketsKept - 1) {
                dropTickets { key, _ in key == old.key }
            }
        }
        let ticket = UUID().uuidString
        issued += 1
        tickets[ticket] = Ticket(connection: connection, intent: intent, at: at, order: issued, postedUnder: postedUnder, postedBy: postedBy)
        lastTicket = ticket
        return ticket
    }

    /// Spends `ticket` (even when it does not match) and says whether it allows this frame: the
    /// same connection, within its lifetime, and the frame is its pick.
    public func redeem(_ ticket: String, connection: Int, method: String?, params: [String: Any]) -> Bool {
        redeem(ticket, connection: connection, pick: AgentPaneGesturePick(method: method, params: params),
               sessionId: params["sessionId"] as? String)
    }

    /// Spends `ticket`; true when it was this connection's, still fresh, for exactly `pick`, for
    /// `sessionId` when it is bound to a chat, and no upload holds it any more. A prompt ticket bound
    /// to no chat is a prompt held for the trust answer or behind a harness switch, whose chat may
    /// not exist yet when it is held; it never held an upload (``holdForUpload``), so no file goes
    /// with it to another chat (and a chat's uploads resolve only in that chat).
    public func redeem(_ ticket: String, connection: Int, pick: AgentPaneGesturePick?, sessionId: String? = nil) -> Bool {
        if let seed = redeemSeed(ticket, pick: pick) { return seed }
        guard let held = tickets[ticket] else { return false }
        dropTickets { key, _ in key == ticket }
        let allowed = held.connection == connection && held.isFresh(now()) && held.intent.matches(pick) && held.uploads.isEmpty
            && held.intent.sessionId.map { $0 == sessionId } != false && isGrantStanding(held)
        if allowed, let by = held.postedBy {
            actAsMe?.recordLetThrough(method: held.intent.method, holder: by.holder, driver: by.driver)
        }
        return allowed
    }

    /// A posted ticket (``Ticket/postedUnder``) stands only while the grant is on and was not turned off
    /// since it was reserved; the person's own ticket always does.
    private func isGrantStanding(_ held: Ticket) -> Bool {
        guard let under = held.postedUnder else { return true }
        guard let actAsMe else { return false }
        return actAsMe.isOn && actAsMe.revocations == under
    }

    /// Starts `ticket`'s clock again: a permission answer's ticket the person's Fork first paid for,
    /// held while the App forks the machine (``AgentPaneForkFirst``). False when it is gone (a
    /// reconnect, a newer answer, or it expired while another ticket was reserved).
    func renew(_ ticket: String) -> Bool {
        guard tickets[ticket] != nil else { return false }
        tickets[ticket]?.at = now()
        return true
    }

    /// Drops `ticket`, unspent (a Fork first whose fork failed).
    func drop(_ ticket: String) { dropTickets { key, _ in key == ticket } }

    /// Drops every ticket (a reconnect, the end of a harness switch, the page's release).
    /// A seeded prompt's ticket stays: it belongs to the pane's one seed, not to a connection.
    public func clearTickets() { startPicks = nil; dropTickets { _, _ in true } }

    /// Drops picks after a prompt goes out, but keeps every other prompt's own send ticket. A
    /// rapid second Enter must not be invalidated by the first prompt reaching the relay first.
    public func clearTicketsKeepingPrompts() {
        startPicks = nil
        dropTickets { _, ticket in ticket.intent.method != "session/prompt" }
    }

    /// Drops the tickets of `connection` (it closed), but the person's own send tickets
    /// (``isCarriedSend(_:)``): ``carrySendTickets(to:)`` gives them to the pane's next connection.
    public func clearTickets(connection: Int) { dropTickets { $1.connection == connection && !Self.isCarriedSend($1) } }

    /// The pane's connection `connection` opened: every ticket of an earlier one ends but the person's
    /// own send tickets, which are its now. The page binds the person's Enter to its prompt at once and
    /// sends the prompt after its waits; under load the connection is replaced in between (a stalled
    /// stream reconnects, acpmux restarts), and the Enter's gesture is already in the ticket (Leo,
    /// 2026-11-06: his typed message came back "Not sent" at load 150-330 after a relaunch). Each still
    /// redeems once, for its own promptId, within its lifetime; a posted gesture's ticket, a pick and an
    /// upload's hold still end with their connection.
    public func carrySendTickets(to connection: Int) {
        dropTickets { _, ticket in !Self.isCarriedSend(ticket) }
        for key in tickets.keys { tickets[key]?.connection = connection }
    }

    /// A send ticket the person's own gesture paid for, with no upload holding it (`session/prompt` or `cloud.startChat`, cmux#73990).
    private static func isCarriedSend(_ ticket: Ticket) -> Bool {
        ["session/prompt", "cloud.startChat"].contains(ticket.intent.method) && ticket.postedUnder == nil && ticket.uploads.isEmpty
    }

    // MARK: A send ticket held by its uploads

    /// `uploads.begin`'s check: `ticket` is the send ticket the person's Send reserved on this
    /// `connection` for exactly `promptId` in chat `sessionId` (``AgentPaneGestureIntent/sessionId``),
    /// still fresh, and a posted one only under its standing grant. Then `upload` holds it: the ticket's clock stands still while any of its
    /// uploads is in progress, so a file of any size still sends. Not spent; false refuses the upload.
    public func holdForUpload(_ ticket: String, upload: String, connection: Int, sessionId: String, promptId: String) -> Bool {
        let at = now()
        dropEndedHolds()
        guard var held = tickets[ticket], held.connection == connection, held.intent.method == "session/prompt",
              held.intent.sessionId == sessionId,
              held.intent.params == ["promptId": .string(AgentPaneHandoffPrompt(id: promptId).ownID)],
              !holdsTicket(upload: upload) else { return false }
        if held.uploads.isEmpty { held.stoppedAt = at }
        held.uploads[upload] = at
        tickets[ticket] = held
        return true
    }

    /// An upload holding a send ticket made progress (a chunk was acknowledged). False when its
    /// hold ended: the uploader stops.
    public func uploadProgressed(_ upload: String) -> Bool {
        let at = now()
        dropEndedHolds()
        guard let key = tickets.first(where: { $0.value.uploads[upload] != nil })?.key else { return false }
        tickets[key]?.uploads[upload] = at
        return true
    }

    /// An upload holding a send ticket finished or was cancelled: its hold ends, and when it was
    /// the last, the ticket's clock runs again from where it stopped. False when it held none.
    @discardableResult
    public func releaseUpload(_ upload: String) -> Bool {
        let at = now()
        dropEndedHolds()
        guard let key = tickets.first(where: { $0.value.uploads[upload] != nil })?.key, var held = tickets[key] else { return false }
        held.uploads.removeValue(forKey: upload)
        held.finishing.remove(upload)
        if held.uploads.isEmpty, let stopped = held.stoppedAt {
            held.at += at - stopped
            held.stoppedAt = nil
        }
        tickets[key] = held
        return true
    }

    /// Whether `upload` holds a send ticket whose grant still stands (``isGrantStanding(_:)``).
    public func holdsTicket(upload: String) -> Bool {
        tickets.values.contains { $0.uploads[upload] != nil && isGrantStanding($0) }
    }

    /// Drops the tickets that expired, and the posted ones whose grant was turned off since they
    /// were reserved: their uploads stop (``onUploadHoldsEnded``).
    private func dropEndedHolds() {
        let at = now()
        dropTickets { !$1.isFresh(at) || !isGrantStanding($1) }
    }

    // MARK: A seeded prompt's ticket (cx-k21v gap 4)

    /// The ticket of a prompt a person's own action seeded (``AgentPaneSeed/PromptBy``): issued
    /// once, with the seed, when the handshake hands the prompt out. It lets that one prompt (its
    /// promptId) go out without a live gesture, and one start of a new chat on another machine
    /// before it (`session/new` on a remote wire). Single use: the prompt that redeems it, any
    /// other frame that names it, or its lifetime ends it.
    struct SeedTicket {
        var ticket: String
        var promptId: String
        var at: TimeInterval
        /// The one remote start it allows was used.
        var started = false
    }

    private var seedTicket: SeedTicket?

    /// A prompt the CLI, MCP or a script seeded gets no seed ticket: it waits in the composer for
    /// the person's own Send, though a typed Send needs no gesture. Set when the handshake hands
    /// such a prompt out; the first prompt the person sends ends it.
    public private(set) var automationSeedWaits = false

    public func holdAutomationSeed() { automationSeedWaits = true }

    func releaseAutomationSeed() { automationSeedWaits = false }

    /// Issues the seeded prompt's ticket and its promptId (a new one replaces an older one).
    /// Takes no live gesture: the person's action that seeded the prompt is the gesture.
    public func issueSeedTicket() -> (promptId: String, ticket: String) {
        let issued = SeedTicket(ticket: UUID().uuidString, promptId: UUID().uuidString.lowercased(), at: now())
        seedTicket = issued
        #if DEBUG || CMUX_BENCH_HOOKS
        lastSeed = (issued.promptId, issued.ticket)
        #endif
        return (issued.promptId, issued.ticket)
    }

    /// Uses the seed ticket's one start of a new chat on another machine: true once, while the
    /// ticket is fresh and its prompt was not sent yet.
    public func takeSeedStart() -> Bool {
        guard var seed = seedTicket, !seed.started, now() - seed.at <= Self.heldPromptLifetime else { return false }
        seed.started = true
        seedTicket = seed
        return true
    }

    /// Spends the seed ticket when `ticket` is it: true when it is fresh and `pick` is its prompt.
    /// Nil when `ticket` is not the seed ticket (the connection's tickets decide).
    private func redeemSeed(_ ticket: String, pick: AgentPaneGesturePick?) -> Bool? {
        guard let seed = seedTicket, seed.ticket == ticket else { return nil }
        seedTicket = nil
        return now() - seed.at <= Self.heldPromptLifetime
            && pick?.method == "session/prompt" && pick?.params == ["promptId": .string(seed.promptId)]
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// The last seed ticket issued, for the DEBUG replay check (`gesture_state replay_seed`).
    private var lastSeed: (promptId: String, ticket: String)?

    /// Redeems the last seed ticket again for its own prompt, as a page that replays it would:
    /// false once it was spent (DEBUG proof that the ticket is single use); nil when none was issued.
    public func replayLastSeedTicket(connection: Int) -> Bool? {
        guard let lastSeed else { return nil }
        return redeem(lastSeed.ticket, connection: connection,
                      pick: AgentPaneGesturePick(method: "session/prompt", params: ["_meta": ["acpmux": ["promptId": lastSeed.promptId]]]))
    }
    #endif

    /// Ends the seed ticket (a prompt went out without it).
    public func dropSeedTicket() { seedTicket = nil }

    /// Whether a seed ticket is outstanding, and whether its start was used (DEBUG `gesture_state`).
    public var seedTicketState: (outstanding: Bool, started: Bool) { (seedTicket != nil, seedTicket?.started == true) }

    var ticketCount: Int { tickets.count }
    /// The last ticket issued (tests replay it).
    private(set) var lastTicket: String?
}

/// The permission options the daemon sent this pane, so the relay knows whether an answer allows or
/// denies. Fed off the main thread, from one parse of each daemon frame (ad349, round 8): options are
/// read only from their fixed places, never by walking the frame, so model content (a tool call's
/// raw input, a transcript update) can never make an option a deny:
/// - `_acpmux/permission_pending`: `params.permissionId`, `params.request.options`;
/// - a `permission_request` event the daemon recorded (`dir` "mux") in the `_acpmux/event` stream,
///   or in `result.events` of a reply to `_acpmux/attach` or `_acpmux/events`: `msg.permissionId`,
///   `msg.request.options`.
/// An option id seen with two kinds counts as allow (it needs a gesture). A request whose
/// `request.toolCall._meta.acpmux.question` (the daemon's normalized question) is an object is a
/// question; its items' ids and prompts are the keys its `answers` may use (``questionKeys(permissionId:)``).
/// A permission seen once without a question is no question (as the policy crate's `is_question`).
///
/// Both maps drop a permission when the daemon settles it (RFD 0191 step 3): the
/// `permission_decision` record (`dir` "mux", `msg.permissionId`) the daemon writes when the
/// prompt is answered, cancelled or expires, in the `_acpmux/event` stream or in a history reply.
/// Records apply in order, so a request after the settle (the same id again) is kept. Never
/// dropped by size: a dropped option reads as unknown, which ``isDeny(permissionId:optionId:)``
/// treats as allow.
public nonisolated final class AcpmuxPermissionOptions: Sendable {
    /// permissionId -> optionId -> whether every kind seen for it denies (`reject_*`).
    private let denies = Mutex<[String: [String: Bool]]>([:])
    /// permissionId -> the item ids and prompts of its question; nil once a request without a
    /// question was seen for it.
    private let questions = Mutex<[String: Set<String>?]>([:])

    /// The replies whose `result.events` hold the daemon's history.
    public static let historyReplies: Set<String> = ["_acpmux/attach", "_acpmux/events"]

    public init() {}

    /// Records the options of every permission request in `text` (a daemon frame, not a reply).
    public func observe(_ text: String) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return }
        observe(object, replyTo: nil)
    }

    /// The same for a parsed daemon frame; `method` is the request a reply answers.
    public func observe(_ object: [String: Any], replyTo method: String?) {
        var found: [(permission: String, option: String, denies: Bool)] = []
        var asked: [(permission: String, keys: Set<String>?)] = []
        // The permissions this frame settles: dropped from both maps before what follows each
        // settle in the frame (a request for the same id again) is added.
        var settled = Set<String>()
        func request(_ record: [String: Any]?) {
            guard let record, let permission = record["permissionId"] as? String else { return }
            let request = record["request"] as? [String: Any]
            asked.append((permission, request.flatMap(Self.questionKeys)))
            guard let options = request?["options"] as? [Any] else { return }
            for case let option as [String: Any] in options {
                guard let id = option["optionId"] as? String, let kind = option["kind"] as? String else { continue }
                found.append((permission, id, kind.hasPrefix("reject")))
            }
        }
        func event(_ value: Any?) {
            guard let event = value as? [String: Any], event["dir"] as? String == "mux" else { return }
            switch event["kind"] as? String {
            case "permission_request": request(event["msg"] as? [String: Any])
            case "permission_decision":
                guard let permission = (event["msg"] as? [String: Any])?["permissionId"] as? String else { return }
                settled.insert(permission)
                found.removeAll { $0.permission == permission }
                asked.removeAll { $0.permission == permission }
            default: return
            }
        }
        switch object["method"] as? String {
        case "_acpmux/permission_pending": request(object["params"] as? [String: Any])
        case "_acpmux/event": event(object["params"])
        case nil:
            guard let method, Self.historyReplies.contains(method),
                  let events = (object["result"] as? [String: Any])?["events"] as? [Any] else { return }
            events.forEach(event)
        default: return
        }
        if !settled.isEmpty {
            let ended = settled
            denies.withLock { denies in for permission in ended { denies.removeValue(forKey: permission) } }
            questions.withLock { questions in for permission in ended { questions.removeValue(forKey: permission) } }
        }
        if !asked.isEmpty {
            questions.withLock { questions in
                for entry in asked {
                    let before: Set<String>? = questions[entry.permission] ?? Set<String>()
                    // updateValue keeps a nil (no question) entry; a subscript set of nil removes it.
                    questions.updateValue(before.flatMap { old in entry.keys.map { old.union($0) } }, forKey: entry.permission)
                }
            }
        }
        if !found.isEmpty {
            denies.withLock { denies in
                for entry in found {
                    denies[entry.permission, default: [:]][entry.option] = (denies[entry.permission]?[entry.option] ?? true) && entry.denies
                }
            }
        }
    }

    /// The permissions each map holds (tests and benches: settled ones are gone).
    var heldCount: (denies: Int, questions: Int) {
        (denies.withLock { $0.count }, questions.withLock { $0.count })
    }

    /// The keys `answers` may use for `permissionId`: its question's item ids and prompts; nil
    /// when the pane never saw it as a question (a tool permission, or an unknown one).
    public func questionKeys(permissionId: String) -> Set<String>? {
        questions.withLock { $0[permissionId] ?? nil }
    }

    /// The item ids and prompts of a question request. Claude Code's native
    /// `AskUserQuestion` shape predates the normalized acpmux envelope, so its
    /// answer keys come from `toolCall.rawInput.questions[].question`.
    static func questionKeys(_ request: [String: Any]) -> Set<String>? {
        if let question = AcpmuxPermissionPrompt.question(request) {
            var keys = Set<String>()
            for case let item as [String: Any] in question["items"] as? [Any] ?? [] {
                for key in ["id", "prompt"] { if let value = item[key] as? String { keys.insert(value) } }
            }
            return keys
        }
        let tool = request["toolCall"] as? [String: Any]
        let meta = tool?["_meta"] as? [String: Any]
        guard (meta?["claude"] as? [String: Any])?["tool"] as? String == "AskUserQuestion",
              let questions = (tool?["rawInput"] as? [String: Any])?["questions"] as? [Any] else { return nil }
        let keys = questions.compactMap { ($0 as? [String: Any])?["question"] as? String }
        return Set(keys)
    }

    /// True when the pane saw `permissionId` offer `optionId` and the stored value says it does not
    /// deny. The stored value is the AND of "denies" over every sighting of that option, so one
    /// sighting with a kind that is not `reject_*` makes it an allow here (cx-0q7o: a permission
    /// ticket is reserved only for such an option). acpmux decides by the real kind of the pending
    /// prompt.
    public func isKnownAllow(permissionId: String, optionId: String) -> Bool {
        denies.withLock { $0[permissionId]?[optionId] == false }
    }

    /// The pending permissions as the `check_frame` op reads them: each option's deny, and each
    /// question's keys (null: seen without a question). Settled ones are already dropped.
    var checkState: (denies: [String: [String: Bool]], questions: [String: Any]) {
        let questions = questions.withLock { $0.mapValues { keys -> Any in keys.map(Array.init) ?? NSNull() } }
        return (denies.withLock { $0 }, questions)
    }

    /// True only when `optionId` is a known deny of `permissionId`; an unknown option counts as allow.
    public func isDeny(permissionId: String, optionId: String) -> Bool {
        denies.withLock { $0[permissionId]?[optionId] == true }
    }
}
