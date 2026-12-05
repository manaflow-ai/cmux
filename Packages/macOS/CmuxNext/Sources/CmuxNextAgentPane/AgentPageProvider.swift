import CmuxNextApps
public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

public extension PageDescriptor {
    /// The agent pane, and with it the new tab page (react-pages.md, agent pane move). It reaches
    /// only its own `cmux.agent.*` ops; the app actions it may run are checked by
    /// ``AgentPaneModel`` (`cmux.agent.action.run`), so it lists no shared native op.
    /// It opens no connection of its own (the host's native transport, AgentPaneTransport, carries
    /// acpmux; the Debug dev loop loads a Vite page in the legacy host, which sends no header), shows
    /// loopback previews and render cards (AgentPaneRenderFrame) in frames, and runs only its own script files, no inline script
    /// (plus WebAssembly compilation, `'wasm-unsafe-eval'`, for Ondine's Mermaid diagrams). The page's
    /// meta CSP says the same (build-agent-pane-web.sh; AgentPageCSPAlignmentTests); the host runs the
    /// user's registry.js through evaluateJavaScript, which the CSP does not govern. It plays video
    /// and audio only from its own origin: the files the host granted (``AgentPaneMediaGrants``),
    /// served in byte ranges under `__media/` (``AgentPageMediaResource``), its app sections'
    /// bundle images under `__appbundle/` (``AppsPanelsPageProvider``), and the chart and diagram
    /// libraries (Ondine, Mermaid, Vega) under `__lib/` (``AgentPageResources``).
    static let agent = PageDescriptor(
        id: "cmux.agent", resource: "agent-pane", namespaces: [AgentPageOps.namespace, AppsPanelsPageProvider.namespace, CustomizeChatPage.namespace],
        nativeOps: [PageVisibleSlices.stream],
        csp: PageCSP(connect: ["'none'"],
                     frame: [AgentPaneRenderFrame.source, "cmux-page://cmux.agent/__artifact", "http://localhost:*", "http://127.0.0.1:*", "https://localhost:*", "https://127.0.0.1:*"],
                     media: ["'self'"],
                     script: ["'wasm-unsafe-eval'"], inlineScript: false),
        dynamicPrefixes: [AgentPageMediaResource.prefix, AgentPaneChatSnapshots.prefix, AppsPanelsPageProvider.bundlePrefix,
                          MarkdownPageResource.library],
        // Permission cards (Allow once, Allow for chat), tool cards, Push, Apply and Remove act on one click and
        // appear when the agent decides: a click meant only to bring the window forward must not answer them.
        acceptsFirstMouse: false)
}

/// The `cmux.agent.*` ops: one per method of the old `agentSession` bridge, with the same params.
/// The op name is the method name, except the two renamed for the namespace.
public nonisolated struct AgentPageOps {
    public nonisolated init() {}
    public static let namespace = "cmux.agent."

    /// Op suffix to the old bridge method that ``AgentPaneRequest`` parses.
    static let methods: [String: String] = {
        var methods = Dictionary(uniqueKeysWithValues: [
            "pane.checkpointAvailability", "pane.commandAvailability", "pane.composerFilled", "pane.framePacing", "pane.painted", "pane.renderFailed", "pane.launchSettle", "pane.inputEchoed", "pane.clientReady", "pane.renderRate", "pane.saveLog", "pane.saveFile", "pane.finishSound", "pane.showContextUsage", "pane.showDictation", "pane.setScrollToBottomOnSend", "pane.setDisplay", "pane.setAttachmentView", "pane.setComposerRing", "pane.setDictationSource", "pane.setRemoteControl", "pane.noticeAction", "tips.state",
            "pane.edit", "pane.setQuickActions", "tab.open", "run.attach", "tab.typeAhead", "tab.jump", "cloud.preview.open",
            "newTab.remember", "newTab.setTemplate", "nowPlaying.command", "readAloud.speak", "readAloud.stop", "chat.attention.open", "newTab.inputReady", "newTab.touched", "newTab.context", "newTab.cloudPick", "newTab.warm", "newTab.toolbarMenu", "shortcut.edit", "action.run", "editors.list", "file.open", "browser.open",
            "project.list", "project.icon", "folder.complete", "agent.avatar", "agent.avatar.set", "agent.avatar.remove", "agent.mini", "agent.mini.show", "chief.face", "harness.symbol", "project.browse", "workspace.chooseFolder", "workspace.useFolder", "chat.folder.choose", "machine.share.self", "share.op", "chat.attach.choose", "chat.attach.dropped", "chat.attach.source", "chat.attach.external", "attachment.sourceIcon", "app.action", "chats.open", "chats.resume", "chats.openInTerminal", "chats.watch", "chats.page",
            "quick.dismiss", "quick.openInWindow", "quick.startInBackground", "quick.setOnTop", "quick.setCollapsed", "quick.floatingState", "quick.context", "pane.action", "pane.moveToMachine", "pane.tabState", "pane.tabRowTools", "pane.sessionInfo", "pane.sessionInfo.overlays", "pane.sessionInfo.pinch", "pane.glass", "pane.toastAvoidance", "pane.toast", "pane.copyText", "pane.tabRowTools.set", "pane.tabRowTools.openMenu", "customizations.menu", "chat.toolCard.respond", "chat.computerUsePreview", "chat.upload", "chat.btw.inline", "chat.sideChat", "chat.subagentBack", "chat.subagentPane", "chat.subagentShown", "chat.processTerminal", "chat.openTab", "chat.tryAnotherApproach", "cloud.folder.add", "chat.offer.open", "chat.asks.open", "chat.asks.answer", "chat.newHere", "chat.unsentDraft", "chat.cloudStartQueue", "chat.leftover", "chat.leftoverTaken", "chat.scrollAnchor", "chat.scrollAnchor.get", "chat.tail", "chat.tail.get", "chat.snapshot.put", "chat.snapshot.get", "chat.startPick", "chat.draftAttachments", "chat.draftAttachments.get", "chat.asks.pending",
            "shell.run", "shell.read", "shell.stop", "harness.update", "harness.restart",
            "git.diff", "git.status", "git.commit", "git.push", "git.worktree.create", "git.worktree.apply", "git.worktree.remove", "git.worktree.setup", "git.worktree.setup.run", "git.githubRepository", "file.search", "git.checkpoint.diff", "turn.undo", "git.stage", "git.unstage", "git.stageHunk", "git.unstageHunk", "git.pullRequest", "project.instructions", "project.addFiles", "composer.capture",
            "externalAccess.openSettings",
            "dictation.toggle", "dictation.handoff", "dictation.sources", "dictation.start", "dictation.stop", "dictation.cancel", "dictation.openSettings", "dictation.audio", "dictation.recording.upload", "dictation.recording.cancel",
            "transport.open", "transport.send", "transport.close", "transport.ack", "transport.gesture", "transport.gesture.release",
            "chat.missing", "uiPointer.report", "designSelection.released", "acpmux.restart", "sandbox.run", "sandbox.state", "cloud.signIn", "cloud.signInCancel", "cloud.setUp", "cloud.setupState", "cloud.setup.state", "cloud.connect", "cloud.useMyGitHubLogin", "cloud.startChat", "cloud.repickChat", "cloud.answerStart", "cloud.handoffTurn",
            // Fork before a risky step (paneSnapshot.ts forkFirst): its own line so the list above merges cleanly.
            "cloud.forkFirst",
            // The pricing card's Subscribe (cloud.plan.subscribe {plan}: pro or max), which opens that plan's checkout.
            "cloud.plan.subscribe",
            // The composer streams every upload (cloudUploads.ts); without these the page fell back to one frame, which refuses a file over 24 MiB (#28647).
            "chat.upload.begin", "chat.upload.chunk", "chat.upload.finish", "chat.upload.cancel",
            // The model menu's Add account (App.tsx); the old bridge took it, the page host refused it unknown_op.
            "account.add",
            // The page's flicker detector (``AgentPageFlickerLog``): answered by ``onFlicker`` before
            // the model, never logged. Without it the page host's pages wrote no line of their own.
            AgentPageFlickerLog.method,
            // A chat's unsent prompts (``AgentPaneUnsentPrompts``): answered before the model, never logged.
            "chat.unsentPrompt.put", "chat.unsentPrompt.remove", "chat.unsentPrompts.get", "chat.rows.open", "chat.rows.close", "chat.rows.page", "chat.rows.blob", "chat.rows.taken",
        ].map { ($0, $0) })
        for action in AgentPaneIMessageAction.allCases { methods["imessage.\(action.rawValue)"] = "imessage.\(action.rawValue)" }
        for method in AgentPaneReplyRequest.methods.union(AgentPaneEnvironmentRequest.methods).union(AgentPaneCloudMachineRequest.methods).union(AgentPaneCloudRepositoryRequest.methods)
            .union(AgentPaneCloudEnvironmentRequest.methods).union(AgentPaneCloudFolderEnvRequest.methods).union(AgentPaneGitHubRequest.methods).union(AgentPaneCloudReservationRequest.methods).union(AgentPaneCloudTurnRewind.methods).union(AgentProjectPaletteRequest.methods)
            .union(AgentPaneCloudSnapshotRequest.methods).union(AgentPaneCloudSpareWarmRequest.methods) { methods[method] = method }
        methods["handshake"] = "ready"
        methods["session.persist"] = "chat.persistSession"
        return methods
    }()

    /// Every op the agent page may call.
    public static let all: [String] = methods.keys.sorted().map { namespace + $0 }

    /// The old bridge method for `op`, or nil for an op the page does not have.
    static func method(for op: String) -> String? {
        guard op.hasPrefix(namespace) else { return nil }
        return methods[String(op.dropFirst(namespace.count))]
    }
}

/// Serves the agent page's calls with the pane's ``AgentPaneModel``, as the old `agentSession`
/// handler did. `prepare` returns the model for a request (and does the view work a handshake
/// needs, such as pushing the theme again); nil means the pane is closed.
@MainActor
public final class AgentPageProvider: PageProvider {
    public typealias Prepare = @MainActor (AgentPaneRequest) -> AgentPaneModel?
    public static let maximumBufferedEvents = 8_192
    private static let replayBatchSize = 128

    /// The stream of host pushes (``AgentPageEvent``) the page subscribes to once its
    /// `cmuxAcpmuxBridge` is installed.
    public static let hostEvents = "cmux.agent.host.events"

    private let prepare: Prepare
    private let tailGeneration = AgentPaneTailCache.shared.generation
    private var listeners: [UInt64: @MainActor (JSONValue) -> Void] = [:]
    private var bufferedEvents: [AgentPageEvent] = []
    private var transportConnection: Int?
    private var deliveryOverflowed = false
    private var nextDeliveryID: UInt64 = 1
    private var activeDeliveryID: UInt64?
    private var droppedPublicationIDs: Set<UInt64> = []
    private var deliveredPublicationIDs: Set<UInt64> = []
    private var pendingPublicationCounts: [UInt64: Int] = [:]
    private var bufferedQueueOverflowed = false
    private var overflowedPendingListeners: Set<UInt64> = []
    private final class PendingEvents {
        var events: [AgentPageEvent]
        var next = 0
        var requeued = false

        init(_ events: [AgentPageEvent]) {
            self.events = events
        }

        func requeueRemaining() -> [AgentPageEvent] {
            guard !requeued else { return [] }
            requeued = true
            let remaining = Array(events[next...])
            next = events.count
            return remaining
        }

        func compactDelivered() {
            guard next >= 128, next * 2 >= events.count else { return }
            events.removeFirst(next)
            next = 0
        }
    }
    private var pendingEvents: [UInt64: PendingEvents] = [:]
    private var nextListener: UInt64 = 1
    /// The current state a new subscriber gets first (theme, shortcuts, preview, customization),
    /// as the old host pushed it again on every handshake.
    public var replay: (@MainActor () -> [AgentPageEvent])?
    /// Runs a composer menu edit (`pane.edit`) in the page view; ``AgentPanePageHost`` sets it.
    public var onEdit: (@MainActor (AgentPaneEditCommand) -> Void)?
    /// The pane's own acpmux socket (``AgentPaneModel/pendingAsksSocket``), asked at each
    /// `chat.asks.pending`: its chats are read there and nowhere else. ``AgentPaneView`` sets it;
    /// until then, and whenever it is nil, the op answers null.
    public var pendingAsksSocket: @MainActor () -> String? = { nil }
    /// Reads `chat.asks.pending` through ``pendingAsksSocket`` (tests inject the reader).
    public var pendingAsks = AgentPanePendingAsks()
    /// The pane host, available before its handshake or transport socket.
    public var tailHost: (any AgentPaneHostProviding)?
    /// The pane's tab (``AgentPaneModel/tabKey``), which a chat's place is kept by. ``AgentPaneView`` sets it.
    public var tabKey: @MainActor () -> String? = { nil }
    /// Whether this page's chat may keep its drawn copy (``AgentPaneChatSnapshots``): false in an
    /// incognito window, and until ``AgentPaneView`` sets it.
    public var keepsChatSnapshots: @MainActor () -> Bool = { false }
    /// The debug UI pointer report from an app-owned page. The native picker
    /// owns the crop and composer delivery; the page only supplies metadata.
    public var onUiPointerReport: @MainActor (JSONValue) -> Void = { _ in }
    /// The ids of browser picks that left the composer (`designSelection.released {ids}`): removed
    /// or sent. ``AgentPaneView`` passes them to the browser, which takes their pins off the page.
    public var onDesignSelectionReleased: @MainActor ([String]) -> Void = { _ in }
    /// The page's flicker events (`diag.flicker`, `{events}`), for the pane's ring file
    /// (``AgentPageFlickerLog/recordPage(_:page:pid:)``). ``AgentPaneView`` sets it; until then they are dropped.
    public var onFlicker: @MainActor (JSONValue) -> Void = { _ in }

    var onHandshake: (@MainActor () -> Void)?
    var onProjectPalette: (@MainActor (String, JSONValue, Bool) -> JSONValue)?

    public init(prepare: @escaping Prepare) {
        self.prepare = prepare
    }

    public var eventDeliveryID: UInt64? { activeDeliveryID }

    public func transportDidOpen(_ connection: Int) {
        guard transportConnection != connection else { return }
        transportConnection = connection
        droppedPublicationIDs.removeAll(keepingCapacity: true)
        if bufferedQueueOverflowed { bufferedEvents.removeAll(keepingCapacity: true) }
        bufferedQueueOverflowed = false
        for id in overflowedPendingListeners {
            pendingEvents.removeValue(forKey: id)
            guard let listener = listeners[id] else { continue }
            for event in replay?() ?? [] { listener(event.data) }
        }
        overflowedPendingListeners.removeAll(keepingCapacity: true)
        let pendingIDs = Set(pendingEvents.values.flatMap { pending in
            pending.events.dropFirst(pending.next).compactMap(\.deliveryID)
        })
        deliveredPublicationIDs = deliveredPublicationIDs.intersection(pendingIDs)
        pendingPublicationCounts.removeAll(keepingCapacity: true)
        for pending in pendingEvents.values {
            for event in pending.events.dropFirst(pending.next) { addPending(event) }
        }
        deliveryOverflowed = false
    }

    public var eventsAfterSubscribeReply: Bool { true }

    public func eventDeliveryDropped(stream: String, data: JSONValue, publicationID: UInt64? = nil) {
        guard stream == Self.hostEvents,
              case .string(let kind)? = data["kind"],
              let publicationID else { return }
        guard droppedPublicationIDs.insert(publicationID).inserted else { return }
        if droppedPublicationIDs.count > Self.maximumBufferedEvents {
            droppedPublicationIDs.removeAll(keepingCapacity: true)
        }
        deliveredPublicationIDs.remove(publicationID)
        let value = data["value"] ?? .null
        appendRequeued([AgentPageEvent(kind: kind, value: value, deliveryID: publicationID)])
    }

    /// Sends `event` to every subscribed page.
    @discardableResult
    public func publish(_ event: AgentPageEvent) -> Bool {
        let publicationID = event.deliveryID ?? nextDeliveryID
        if event.deliveryID == nil { nextDeliveryID &+= 1 }
        let event = event.deliveryID == nil
            ? AgentPageEvent(kind: event.kind, value: event.value, deliveryID: publicationID)
            : event
        if deliveryOverflowed, event.kind == "transport", event.value["closed"] != nil {
            for id in listeners.keys.sorted() { listeners[id]?(event.data) }
            return true
        }
        guard !deliveryOverflowed else { return false }
        guard !listeners.isEmpty else {
            guard bufferedEvents.count < Self.maximumBufferedEvents else {
                bufferedQueueOverflowed = true
                deliveryOverflowed = true
                return false
            }
            bufferedEvents.append(event)
            return true
        }
        var accepted = true
        let hasPendingListener = listeners.keys.contains { pendingEvents[$0] != nil }
        for id in listeners.keys.sorted() {
            let previousDeliveryID = activeDeliveryID
            activeDeliveryID = event.deliveryID
            if let pending = pendingEvents[id] {
                guard pending.events.count - pending.next < Self.maximumBufferedEvents else {
                    deliveryOverflowed = true
                    overflowedPendingListeners.insert(id)
                    accepted = false
                    activeDeliveryID = previousDeliveryID
                    continue
                }
                pending.events.append(event)
                addPending(event)
            } else {
                if let deliveryID = event.deliveryID, hasPendingListener {
                    deliveredPublicationIDs.insert(deliveryID)
                }
                listeners[id]?(event.data)
            }
            activeDeliveryID = previousDeliveryID
        }
        return accepted
    }

    public var hasSubscribers: Bool { !listeners.isEmpty }

    /// The provider's buffers for `debug.agent_pane pacer`: whether host pushes reach the page or
    /// wait here (no subscriber, a replay still draining, an overflow).
    public var debugState: [String: Any] {
        ["listeners": listeners.count, "buffered": bufferedEvents.count,
         "pending": pendingEvents.values.reduce(0) { $0 + $1.events.count - $1.next },
         "overflowed": deliveryOverflowed, "transportConnection": transportConnection ?? -1]
    }

    public func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                          onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        guard stream == Self.hostEvents else { throw PageError.unknownOp(stream) }
        if listeners.isEmpty { droppedPublicationIDs.removeAll(keepingCapacity: true) }
        if listeners.isEmpty { deliveredPublicationIDs.removeAll(keepingCapacity: true) }
        if listeners.isEmpty { pendingPublicationCounts.removeAll(keepingCapacity: true) }
        if deliveryOverflowed, listeners.isEmpty {
            bufferedEvents.removeAll(keepingCapacity: true)
            deliveryOverflowed = false
            bufferedQueueOverflowed = false
        }
        let id = nextListener
        nextListener += 1
        listeners[id] = onEvent
        let buffered = bufferedEvents
        bufferedEvents.removeAll()
        let pending = PendingEvents(buffered)
        for event in buffered { addPending(event) }
        pendingEvents[id] = pending
        let replayEvents = self.replay?() ?? []
        pending.events.insert(contentsOf: replayEvents, at: pending.next)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.flushPendingEvents(for: id)
        }
        return PageSubscription { [weak self] in self?.cancel(id: id) }
    }

    private func flushPendingEvents(for id: UInt64) {
        guard let pending = pendingEvents[id] else { return }
        guard listeners[id] != nil else {
            requeuePendingEvents(for: id, pending: pending)
            return
        }
        let end = min(pending.events.count, pending.next + Self.replayBatchSize)
        while pending.next < end {
            guard let listener = listeners[id] else {
                requeuePendingEvents(for: id, pending: pending)
                return
            }
            let event = pending.events[pending.next]
            pending.next += 1
            consumePending(event)
            if let deliveryID = event.deliveryID { bufferedEvents.removeAll { $0.deliveryID == deliveryID } }
            let previousDeliveryID = activeDeliveryID
            activeDeliveryID = event.deliveryID
            if let deliveryID = event.deliveryID, pendingPublicationCounts[deliveryID] != nil {
                deliveredPublicationIDs.insert(deliveryID)
            }
            listener(event.data)
            activeDeliveryID = previousDeliveryID
        }
        pending.compactDelivered()
        if pending.next < pending.events.count {
            Task { @MainActor [weak self] in self?.flushPendingEvents(for: id) }
            return
        }
        pendingEvents.removeValue(forKey: id)
    }

    private func cancel(id: UInt64) {
        listeners.removeValue(forKey: id)
        overflowedPendingListeners.remove(id)
        if let pending = pendingEvents.removeValue(forKey: id) {
            let remaining = pending.requeueRemaining()
            removePending(remaining, preservingDelivered: true)
            appendRequeued(remaining)
        }
    }

    private func requeuePendingEvents(for id: UInt64, pending: PendingEvents) {
        pendingEvents.removeValue(forKey: id)
        listeners.removeValue(forKey: id)
        overflowedPendingListeners.remove(id)
        let remaining = pending.requeueRemaining()
        removePending(remaining, preservingDelivered: true)
        appendRequeued(remaining)
    }

    private func appendRequeued(_ events: [AgentPageEvent]) {
        guard !events.isEmpty else { return }
        var byID: [UInt64: AgentPageEvent] = [:]
        for event in bufferedEvents {
            if let deliveryID = event.deliveryID { byID[deliveryID] = event }
        }
        let uniqueEvents = events.filter { event in
            guard let deliveryID = event.deliveryID else { return false }
            guard byID[deliveryID] == nil, !deliveredPublicationIDs.contains(deliveryID) else { return false }
            byID[deliveryID] = event
            return true
        }
        let merged = byID.values.sorted { ($0.deliveryID ?? 0) < ($1.deliveryID ?? 0) }
        guard merged.count <= Self.maximumBufferedEvents else {
            bufferedQueueOverflowed = true
            deliveryOverflowed = true
            return
        }
        deliveredPublicationIDs = deliveredPublicationIDs.filter { pendingPublicationCounts[$0] != nil }
        guard !uniqueEvents.isEmpty else { return }
        bufferedEvents = merged
    }

    private func addPending(_ event: AgentPageEvent) {
        guard let deliveryID = event.deliveryID else { return }
        pendingPublicationCounts[deliveryID, default: 0] += 1
    }

    private func consumePending(_ event: AgentPageEvent) {
        guard let deliveryID = event.deliveryID, let count = pendingPublicationCounts[deliveryID] else { return }
        if count == 1 {
            pendingPublicationCounts.removeValue(forKey: deliveryID)
            deliveredPublicationIDs.remove(deliveryID)
        } else {
            pendingPublicationCounts[deliveryID] = count - 1
        }
    }

    private func removePending(_ events: [AgentPageEvent], preservingDelivered: Bool) {
        for event in events {
            guard let deliveryID = event.deliveryID, let count = pendingPublicationCounts[deliveryID] else { continue }
            if count == 1 {
                pendingPublicationCounts.removeValue(forKey: deliveryID)
                if !preservingDelivered { deliveredPublicationIDs.remove(deliveryID) }
            } else {
                pendingPublicationCounts[deliveryID] = count - 1
            }
        }
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        guard let method = AgentPageOps.method(for: op) else { throw PageError.unknownOp(op) }
        // When the page's open of its acpmux socket reached the app: after the handshake the page asks
        // at once, so the time to here is the bridge's (bench_relaunch_reconnect.py PHASES).
        if method == "transport.open" { AgentPaneLaunchTimings.shared.mark("agent_pane.transport_open_asked") }
        // The handshake's marks, as AgentPaneBridge.reply makes them on the WebKit route: without them a CEF
        // page's time from browser created to handshake endpoint is one span, the page's load and `ready`
        // not told apart from the host's handshake (goal startup-matrix, dock rows).
        let handshake = method == "ready"
        if handshake { AgentPaneLaunchTimings.shared.mark("agent_pane.handshake_task_start") }
        // Short words and numbers for the flicker ring file: written off the main thread, answered
        // at once, and never parsed as a pane request nor logged (it comes once a second while the page draws).
        if method == AgentPageFlickerLog.method {
            onFlicker(params)
            return .null
        }
        if AgentProjectPaletteRequest.methods.contains(method) {
            return onProjectPalette?(method, params, context.userGesture) ?? .object(["shown": .bool(false)])
        }
        if method == "pane.edit" { return try edit(params, op: op, context: context) }
        if method == "pane.setScrollToBottomOnSend" || method == "pane.setRemoteControl", !context.userGesture {
            throw PageError(code: PageNativeOp.userOnlyCode, message: "This setting can only be changed by a person")
        }
        // Named, not a prefix: `scrollAnchor` treats anything but `.get` as a write, so a later
        // `chat.scrollAnchor.forget` would have erased a chat's place instead of being refused.
        if AgentPaneScrollAnchors.handles(method: method) { return try Self.scrollAnchor(method, params: params, op: op, tab: tabKey()) }
        if AgentPaneTailCache.handles(method: method) {
            return try await Self.tail(method, params: params, op: op, host: tailHost, pageGeneration: tailGeneration)
        }
        // The chat's drawn copy for its next document (AgentPaneChatSnapshots): the chat's, never the model's.
        if AgentPaneChatSnapshots.handles(method: method) {
            return try await AgentPaneTailCache.shared.snapshots.reply(method, params: params, op: op, allowed: keepsChatSnapshots(),
                                                                 pageGeneration: tailGeneration)
        }
        // Needs you's read of a chat's open requests: the host's, never the relay's (AgentPanePendingAsks).
        if method == "chat.asks.pending" { return try await pendingAsks.reply(params, op: op, socket: pendingAsksSocket()) }
        // What a split from this chat starts its new chat as (AgentChatStartPicks): the chat's, by its tab.
        if method == AgentChatStartPicks.method {
            if let tab = tabKey() { AgentChatStartPicks.shared.note(AgentChatStartPick(params: params), tab: tab) }
            return .object(["ok": .bool(true)])
        }
        if method == "uiPointer.report" {
            onUiPointerReport(params)
            return .object(["ok": .bool(true)])
        }
        if method == "designSelection.released" {
            // Bounded: a composer holds at most a few dozen chips; only design pick ids pass.
            let ids = (params["ids"]?.arrayValue ?? []).compactMap(\.stringValue)
                .filter { $0.hasPrefix("design-") && $0.count <= 64 }.prefix(64)
            if !ids.isEmpty { onDesignSelectionReleased(Array(ids)) }
            return .object(["ok": .bool(true)])
        }
        if method.hasPrefix("chat.draftAttachments") { return try await Self.draftAttachments(method, params: params, op: op) }
        if AgentPaneUnsentPrompts.handles(method: method) {
            switch await AgentPaneUnsentPrompts.reply(to: method, params: params) {
            case .success(let value): return value
            case .failure(let error): throw PageError(code: error.code, message: error.message)
            }
        }
        AgentPaneTailCache.keepHandOver(of: method, params: params, pageGeneration: tailGeneration)
        // A kept hand-over's tail is the store's, never the model's: it is not walked into Foundation
        // on the main actor for a request that never reads it (cmuxterm-hq#19028).
        let request = AgentPaneRequest(body: ["method": method, "params": Self.withoutHandOver(params, of: method).foundationObject])
        if case .unsupported = request { throw PageError.invalidParams(op) }
        guard let model = prepare(request) else { throw PageError.closed }
        if request == .ready { onHandshake?() }
        if handshake, request == .ready { AgentPaneLaunchTimings.shared.mark("agent_pane.handshake_start") }
        defer { if handshake, request == .ready { AgentPaneLaunchTimings.shared.mark("agent_pane.handshake_end") } }
        // `context.userGesture` is host-authenticated PageRouter state; it cannot be supplied by
        // page params. Pass it through only at this seam so shared-page user-only writes survive a
        // long native menu, while the legacy bridge still uses its pane gesture credit.
        return try Self.value(of: await model.respond(to: request, userGesture: context.userGesture))
    }

    /// `params` less a `chat.subagentPane`'s `handOver` (``AgentPaneTailCache/keepHandOver(of:params:pageGeneration:)``);
    /// every other method's params as they are.
    nonisolated static func withoutHandOver(_ params: JSONValue, of method: String) -> JSONValue {
        guard method == "chat.subagentPane", case .object(var members) = params,
              members.removeValue(forKey: "handOver") != nil else { return params }
        return .object(members)
    }

    /// The value of an ``AgentPaneReply``, or its failure as a ``PageError``. The model's code and
    /// message are kept; its `origin` and `details` travel in the error's details.
    public nonisolated static func value(of reply: [String: Any]) throws -> JSONValue {
        if reply["ok"] as? Bool == true {
            guard let value = reply["value"] else { return .null }
            guard let json = JSONValue(foundation: value) else {
                throw PageError(code: "native.failed", message: "The agent pane reply is not JSON")
            }
            return json
        }
        let error = reply["error"] as? [String: Any] ?? [:]
        var details: [String: JSONValue] = [:]
        if let origin = error["origin"] as? String { details["origin"] = .string(origin) }
        if let inner = error["details"].flatMap(JSONValue.init(foundation:)) { details["details"] = inner }
        throw PageError(code: error["code"] as? String ?? "native.failed",
                        message: error["userMessage"] as? String ?? "",
                        retryable: error["retryable"] as? Bool ?? false,
                        details: details.isEmpty ? nil : .object(details))
    }
}
