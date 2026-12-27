public import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextErrorCapture
import CmuxNextSettings
public import CmuxNextWakeups
import Foundation
import os

// Chromium mode (`browser.defaultEngine` is `chromium`, ``PageEnginePolicy``): the page shows in a
// Chromium page from ``PageWebView/chromiumHosting``, over the same router, theme and scripts. The
// WebKit view stays as an unloaded, hidden subview, so a page that fails in Chromium reopens in
// WebKit at once (``fallBackToWebKit(_:)``) and WebKit-only hosts keep compiling.
extension PageWebView {
    var chromiumZoomScript: String {
        PageChromiumDocumentScripts.pageZoomScript(
            backingScale: Double(window?.backingScaleFactor ?? WindowlessScale.current ?? 1))
    }

    /// Re-syncs every Chromium page in a view subtree with its AppKit state.
    public static func syncChromiumVisibility(in root: NSView) {
        if let page = root as? PageWebView { page.setChromiumVisibility(true) }
        for child in root.subviews { syncChromiumVisibility(in: child) }
    }

    /// Synchronizes the separate Chromium child window with the page's actual visibility.
    /// AppKit does not propagate an ancestor's alpha to a child window, so paint holds call this
    /// explicitly when they make the host transparent. The page's own alpha does not count: a pane
    /// clears its page while it waits for the page's first frame (loading state, move cover), and
    /// a hidden Chromium page draws no frame, so the wait would last until its give-up.
    /// An off-screen parking view's alpha (``PageOffscreenParking``) does not count either:
    /// a prewarmed page waits there to paint before it is adopted. Nor does any ancestor's alpha
    /// once the page lies wholly outside its window's content (``liesOutsideWindowContent``): its
    /// child window shows nothing there, and a hidden page drew a held chat only when its paint
    /// hold gave up (an adopted spare, HQ#5914).
    /// A page out of sight (outside the window's content, or in an off-screen parking) is visible only
    /// while it has to draw there (``drawsAway``, `PageWebView+AwayDrawing`), then hidden like a chat
    /// behind another tab, so it can be frozen and released (CMUX-571).
    public func setChromiumVisibility(_ requested: Bool) {
        guard let session = chromiumSession else { return }
        // Health times only a page whose document can beat: it hears each change of what Chromium was told.
        let wasHidden = session.toldHidden
        defer { if session.toldHidden != wasHidden { healthFeed?.pageVisibilityChanged(self) } }
        guard requested, window != nil, !isHiddenOrHasHiddenAncestor else { return tellChromium(session, visible: false) }
        let ancestors = sequence(first: self as NSView, next: \.superview).dropFirst()
        let clear = ancestors.contains { $0.alphaValue <= 0.001 && !($0 is PageOffscreenParking) }
        let outside = liesOutsideWindowContent
        let shown = outside || !clear
        // Out of sight on purpose: parked, or outside the window under a clear ancestor (the reserved Cmd-N
        // workspace, `addPrewarmedSubview`). A page outside the window with no clear ancestor (a column
        // scrolled out of the viewport) keeps its visibility: nothing lays it out again when it scrolls back.
        let away = shown && (inOffscreenParking || (outside && clear))
        tellChromium(session, visible: away ? drawsAway : shown)
        if away, drawsAway { drawAwayIfNeeded(); boundUnpaintedAwayDrawing() }
        if !away, shown { awayDrawing.resetUnpaintedBound() }
    }

    /// Tells the Chromium page whether it shows. A change for a page that waits in an off-screen parking is counted
    /// there with its main-thread time (``PageOffscreenParking/Counts/visibilityFlips``): each "shown" unhides the
    /// page's view and child window for a page nobody sees.
    private func tellChromium(_ session: PageChromiumSession, visible: Bool) {
        guard visible != session.shows, let parking = offscreenParking else { return session.setVisible(visible) }
        let start = ContinuousClock.now
        session.setVisible(visible)
        parking.noteVisibilityFlip(visible: visible, since: start)
    }
    public var chromiumShows: Bool { chromiumSession?.shows == true } // what ``setChromiumVisibility(_:)`` told the Chromium page last; false on WebKit

    /// What the Chromium page was last told about its visibility (nil: no Chromium page). A page told it is
    /// visible keeps drawing wherever its view is, so the agent page census (`AgentPageLiveness`) reads this.
    public var chromiumReportedVisible: Bool? { chromiumSession.map(\.shows) }

    /// Whether the page is laid out wholly outside its window's content (a page held away until it
    /// drew, as an adopted New Tab spare is). A page or window not laid out yet is not.
    var liesOutsideWindowContent: Bool {
        guard let content = window?.contentView else { return false }
        let page = convert(bounds, to: nil), shown = content.convert(content.bounds, to: nil)
        return !page.isEmpty && !shown.isEmpty && !page.intersects(shown)
    }

    /// The handlers the page scripts post to without a reply, in Chromium mode.
    static let chromiumFireAndForget = [
        PagePaintProbe.handlerName, PageInputReadiness.handlerName, ConsoleErrorCapture.handlerName,
        PageChromiumDocumentScripts.navigateHandler, PageChromiumDocumentScripts.hostDropHandler,
        PageChromiumDocumentScripts.pageDropHandler, PageTitleRowPress.handlerName,
    ]

    /// How long after a drag of files entered the page its drop may still open one in the host.
    static let chromiumDropWindow: TimeInterval = 120

    /// How long after the native drop the page's drop message may still report its files.
    static let chromiumDropConfirmation: TimeInterval = 10

    /// The engine `descriptor` made with `options` shows in now: the one decision every page view
    /// takes (``PageEnginePolicy``, with the app's ``chromiumHosting``).
    ///
    /// - Parameters:
    ///   - descriptor: The page.
    ///   - options: Its engine options.
    ///   - hosting: The Chromium host (the app's ``chromiumHosting`` by default).
    ///   - devServer: The launch's dev server (``PageDevServer/current``, `CMUX_NEXT_PAGES_DEV_URL`;
    ///     nil in Release). Only ``PageSchemeHandler`` serves it, so a page shows on WebKit while it
    ///     is set: on Chromium a tagged DEV build's page kept its bundled files and never hot reloaded.
    /// - Returns: Chromium, or WebKit and why.
    public static func engineDecision(for descriptor: PageDescriptor, options: PageEngineOptions,
                                      hosting: (any PageChromiumHosting)? = PageWebView.chromiumHosting,
                                      devServer: PageDevServer? = PageDevServer.current) -> PageEngineDecision {
        guard let hosting else {
            // No Chromium host (a build or test without one): a page that could not run there keeps
            // its own reason, any other one is on WebKit because Chromium is missing.
            return PageEnginePolicy(preference: .chromium, chromiumAvailable: false).decide(for: descriptor, options: options)
        }
        // Deciding arms the live web loop's watch, so a launch whose first page is a Chromium one
        // still reads web-dev.json. Chromium serves the loop when its shim can
        // (``PageChromiumHosting/setLivePages(_:)``); only then does a live page stay off WebKit.
        WebDevOverrideWatcher.shared.start()
        let live = WebDevOverride.current.isActive
        let chromiumLive = live && hosting.setLivePages(true)
        return PageEnginePolicy(preference: hosting.preference, chromiumAvailable: hosting.isAvailable,
                                chromiumServes: hosting.serves(descriptor),
                                // A projection window still serves through WebKit (``WebProjection``).
                                liveWebOverride: (live && !chromiumLive) || devServer != nil || WebProjection.shared.isActive)
            .decide(for: descriptor, options: options)
    }

    /// The view that takes the keyboard when the page is focused: Chromium's view or the WebKit view.
    public var focusView: NSView { chromiumSession?.page.contentView ?? webViewIfLoaded ?? self }

    /// The Chromium page that shows the page now; nil on WebKit.
    public var chromiumPage: (any PageChromiumPage)? { chromiumSession?.page }

    /// The page zoom both engines show: `uiScale` (unless ``followsUIScale`` is off) times
    /// ``additionalZoom``, times Agent Chat Zoom for a page that ``followsChatZoom``.
    public var pageZoom: Double {
        (followsUIScale ? Double(DesignSettings.shared.uiScale) : 1) * additionalZoom
            * (followsChatZoom ? Double(DesignSettings.shared.agentPaneZoom) : 1)
    }

    // MARK: Engine-neutral document calls

    /// Runs `script` in the page's main frame in whichever engine shows it.
    func evaluateInPage(_ script: String) {
        scriptTarget.evaluate(script)
    }

    /// Loads `url` (a document of this page) in whichever engine shows it.
    func loadDocument(_ url: URL) {
        documentStarted()
        if let chromiumSession {
            chromiumSession.questionKeys?.invalidate()
            navigateChromium(chromiumSession) { $0.load(url) }
        } else if let webView = webViewIfLoaded {
            // The host loaded a document itself: the crash notice's pending WebKit load is moot.
            webKitLoadsOnReload = false
            webView.load(URLRequest(url: url))
        }
    }

    /// Reloads the document in whichever engine shows it.
    func reloadPage() {
        // First, while the old document still draws: its host can take its picture now.
        onDocumentWillChange?(.reload)
        // At once, before WebKit's provisional start or Chromium's bridge: health must not read the
        // crash this reload answers, or the old document's silence, as a page to repair.
        documentStarted()
        chromiumSession?.questionKeys?.invalidate()
        if let chromiumSession { navigateChromium(chromiumSession) { $0.reload() } } else if let webView = webViewIfLoaded { webView.reload() }
    }

    /// Starts a navigation of the Chromium page (`navigate` loads or reloads it) through the bridge,
    /// which turns the Runtime domain on first (``ChromiumPageHostBridge/navigate(_:)``):
    /// the new document gets the page host binding when it is made. A session that ended meanwhile does not navigate.
    func navigateChromium(_ session: PageChromiumSession, _ navigate: @escaping (any PageChromiumPage) -> Void) {
        session.bridge.navigate { [weak self, weak session] in
            guard let self, let session, self.chromiumSession === session else { return }
            navigate(session.page)
        }
    }

    // MARK: Start

    /// Starts the Chromium page and loads the document at ``route`` in it (as it stands once the page
    /// exists, so an ``open(route:)`` meanwhile wins); falls back to WebKit when that fails or the
    /// page does not reach the host in time.
    func startChromium(hosting: any PageChromiumHosting) {
        #if DEBUG || CMUX_BENCH_HOOKS
        traceMark(.chromiumStart)
        #endif
        webViewIfLoaded?.isHidden = true
        chromiumFocusHost = hosting
        let descriptor = descriptor
        #if DEBUG || CMUX_BENCH_HOOKS
        let traced = ChatOpenTrace.shared.isTraced(page: self)
        #endif
        chromiumStart = Task { [weak self] in
            let page: any PageChromiumPage
            do {
                #if DEBUG || CMUX_BENCH_HOOKS
                ChatOpenTrace.shared.makingTracedPage = traced
                #endif
                page = try await hosting.makePage(descriptor)
            } catch {
                // A start cancelled meanwhile (the page fell back or closed) has nothing left to fall back from.
                guard let self, self.chromiumStart?.isCancelled == false else { return }
                self.fallBackToWebKit(.chromiumFailed, detail: "\(error)")
                return
            }
            guard let self, self.chromiumStart?.isCancelled == false else {
                page.close()
                return
            }
            #if DEBUG || CMUX_BENCH_HOOKS
            traceMark(.browserCreated)
            #endif
            await self.attachChromium(page)
        }
    }

    private func attachChromium(_ page: any PageChromiumPage) async {
        let handlers = Self.chromiumFireAndForget + chromiumMessageHandlers.keys.sorted()
        let bridge = ChromiumPageHostBridge(page: page, fireAndForget: handlers)
        let session = PageChromiumSession(page: page, bridge: bridge, clock: chromiumClock)
        page.onEvent = { [weak self] event in self?.chromiumEvent(event) }
        // Agent chats share one renderer (one per site for cmux's page scheme): a hang there takes every
        // chat, so it is restarted by itself, not only from App Health (#45888).
        if descriptor.isAgentPage {
            session.hangRestart = AgentRendererHangRestart(clock: chromiumClock, mayRestart: { [weak self, weak session] in
                guard let self, let session, self.chromiumSession === session, session.page.isUnresponsive else { return false }
                // A restart reloads every page in the renderer: never over unsaved edits (App Health's own rule).
                return !PageRegistry.pages().contains(where: \.holdsEdits)
            }, restart: { [weak self] in self?.restartRenderer() })
        }
        if healthFeed != nil || session.hangRestart != nil {
            let hang = ObservationStream { [weak session] in session?.page.isUnresponsive ?? false }
            // task-owner: the session (`end`); event driven (Observation on the hang monitor's state).
            session.hangWatch = Task { [weak self, weak session] in
                for await unresponsive in hang {
                    guard let self else { return }
                    healthFeed?.pageRenderer(self, unresponsive: unresponsive)
                    session?.hangRestart?.rendererChanged(unresponsive: unresponsive)
                }
            }
        }
        page.resources = { [weak self] url, range in await self?.chromiumResource(url, range: range) ?? .notFound }
        answerAtOnce(on: page)
        // Every setup call goes out now, in order, in this turn, and the first document's load right
        // after them: the page runs DevTools calls in the order sent, so the load does not wait the
        // answers' round trip through the main thread (a warm chat open waited 279 ms there, between
        // `browserCreated` and `navigationStart`, launch-tti job 141274368830). A failed call still
        // fails the setup: the session ends and the page reopens in WebKit.
        let awaitSetUp: @MainActor () async throws -> Void
        var questionKeys: ChromiumQuestionKeyChannel?
        var documentGuard: (@MainActor () async throws -> Void)?
        do {
            awaitSetUp = try bridge.startSetUp(documentScripts: currentChromiumDocumentScripts().sources)
        } catch {
            session.end()
            guard chromiumStart?.isCancelled == false else { return }
            fallBackToWebKit(.chromiumFailed, detail: "setup: \(error)")
            return
        }
        if descriptor.isAgentPage {
            let descriptor = descriptor
            let channel = ChromiumQuestionKeyChannel(page: page, owns: descriptor.owns)
            channel.onInvalidated = { [weak self] in self?.onQuestionKeyChannelChanged?() }
            documentGuard = channel.startDocumentGuard()
            questionKeys = channel
        }
        bridge.install { [weak self] message in await self?.receive(message, engine: .cef) }
        bridge.onMessage = { [weak self] name, body in self?.chromiumMessage(name, body: body) }
        bridge.onFirstMessage = { [weak session] in session?.deadline.cancel() }
        inputReadiness.editor = { [weak self, weak page] edit, expectedEpoch in
            guard let page else { return false }
            return await Self.apply(edit, token: self?.inputReadiness.editToken, expectedEpoch: expectedEpoch, in: page)
        }
        inputReadiness.stateReader = { [weak page] in
            guard let page else { return nil }
            return await Self.readinessState(in: page)
        }
        chromiumSession = session
        scriptTarget.bridge = bridge
        bridge.evaluate(chromiumZoomScript + DesignSettings.shared.interfaceScaleScript(pageZoom: pageZoom))
        page.setZoom(pageZoom)
        page.setAnswersFileChooser(onFilesChosen != nil)
        page.contentView.frame = bounds
        page.contentView.autoresizingMask = [.width, .height]
        addSubview(page.contentView)
        // The WebKit page draws no background (`drawsBackground` off): the Chromium page neither.
        page.setSeeThrough(true)
        applyNativeRects()
        setChromiumVisibility(true)
        #if DEBUG || CMUX_BENCH_HOOKS
        traceMark(.navigationStart)
        #endif
        // The setup left the Runtime domain on: the first document gets the binding when it is made.
        page.load(descriptor.url(route: route))
        let wait = chromiumDeadline
        // The page's first message cancels the deadline (onFirstMessage); ending the session too.
        session.deadline.schedule(after: wait) { @MainActor [weak self, weak session] in
            guard let self, let session, self.chromiumSession === session else { return }
            self.fallBackToWebKit(.chromiumFailed, detail: "no message from the page within \(wait)")
        }
        // The keys belong to the Chromium page now. A pane with a focus model re-applies it, so its
        // record of the focused page and the window's first responder follow (a grant here alone left
        // the hidden WebKit view first responder and the model's page unrecorded: W1, W4).
        if chromiumFocusHost?.focusViewChanged(self) != true, shouldFocusOnAttach == false,
           let firstResponder = window?.firstResponder,
           firstResponder === self || firstResponder === webViewIfLoaded {
            focusPage()
        }
        do {
            try await awaitSetUp()
            try await documentGuard?()
        } catch {
            // A start cancelled or a session replaced meanwhile has nothing left to fall back from.
            guard chromiumStart?.isCancelled == false, chromiumSession === session else { return }
            fallBackToWebKit(.chromiumFailed, detail: "setup: \(error)")
            return
        }
        guard chromiumStart?.isCancelled == false, chromiumSession === session else { return }
        if let questionKeys {
            session.questionKeys = questionKeys
            // The owner may have tried to bind while the setup ran (a page built again with a question
            // already waiting) and found no channel; no later question change tells it to try again,
            // so Return in the typed answer reached the page as a plain key and was refused.
            onQuestionKeyChannelChanged?()
        }
        chatLaunchMark("setup_done")
        #if DEBUG || CMUX_BENCH_HOOKS
        traceMark(.setupDone)
        #endif
    }

    /// Chromium failed for this page: it reopens in WebKit, at the route it showed. A host that
    /// shows the crash notice (``reloadsAfterCrash`` false) gets the notice instead when Chromium
    /// ended under a page that had loaded (`ended`), and the WebKit load waits for its Reload.
    /// `level` is the log's: an expected move (the live web loop, ``reopenForLiveOverride(hosting:)``)
    /// is not an error.
    func fallBackToWebKit(_ reason: PageWebKitReason, detail: String, ended: Bool = false, level: OSLogType = .error) {
        // A Chromium start that fails after the tab closed: the retired web view stays unloaded.
        guard !isClosed else { return }
        // The browser ended: the page it drew went with it, and the WebKit view shows nothing until it loads.
        if ended { onDocumentWillChange?(.contentEnded) }
        chromiumStart?.cancel()
        chromiumStart = nil
        logger.log(level: level, "page \(self.descriptor.id, privacy: .public) reopens in WebKit: \(detail, privacy: .public)")
        chromiumSession?.end()
        chromiumSession = nil
        chromiumUserEventUptime = nil
        chromiumDragFile = nil
        chromiumDragged = nil
        chromiumDropConfirmed = nil
        inputReadiness.editor = nil
        inputReadiness.stateReader = nil
        let webView = ensureWebView()
        scriptTarget.bridge = ensureWebKitBridge()
        engineDecision = .webKit(reason)
        webView.isHidden = false
        router.reset()
        loaded = false
        let repaired = rendererRestartPending
        rendererRestartPending = false
        if ended, !reloadsAfterCrash, !repaired {
            lastTermination = .unknown
            logger.error("page \(self.descriptor.id, privacy: .public) Chromium ended; no automatic reload (the crash notice offers Reload)")
            webKitLoadsOnReload = true
            onCrash?(self, false)
            return
        }
        webView.load(URLRequest(url: descriptor.url(route: route)))
    }

    /// Ends Chromium mode for good (the page closed).
    func endChromium() {
        chromiumStart?.cancel()
        chromiumStart = nil
        chromiumSession?.end()
        chromiumSession = nil
        inputReadiness.editor = nil
        inputReadiness.stateReader = nil
    }

    // MARK: Events

    private func chromiumEvent(_ event: PageChromiumEvent) {
        guard let chromiumSession else { return }
        switch event {
        case .devTools(let json):
            if chromiumSession.questionKeys?.receive(json) == true { return }
            guard !chromiumSession.bridge.receive(devToolsMessage: json),
                  let event = ChromiumPageHostWire.documentEvent(json) else { return }
            chromiumEvent(event)
        case .committed(let url):
            // The Runtime domain is off between navigations, so no context event tells the channel
            // its world went with the old document: the commit does.
            chromiumSession.questionKeys?.documentReplaced()
            // Before the guards: an `about:` commit or one sent back is a new document too.
            chromiumSession.bridge.documentReplaced()
            guard let url, url.scheme != "about" else { return }
            guard PageNavigation.policy(for: url, page: descriptor, userClicked: false, mainFrame: true, hook: onNavigate) == .allow else {
                // A navigation the click script did not catch (a script set `location`): the page
                // comes back, and the URL opens where a link would.
                openOutside(url, modifiers: [])
                let back = descriptor.url(route: route)
                navigateChromium(chromiumSession) { $0.load(back) }
                return
            }
            // The Runtime domain off before the document's scripts run, and the binding again.
            chromiumSession.bridge.documentCommitted(resendInputReadiness: true)
            documentCommitted()
            chromiumSession.bridge.evaluate(chromiumZoomScript)
        case .finished:
            documentFinished()
        case .crashed:
            chromiumSession.bridge.rendererEnded()
            chromiumSession.questionKeys?.invalidate()
            lastTermination = PageTermination(reason: .crash)
            contentProcessTerminated()
        case .ended:
            chromiumSession.bridge.documentReplaced()
            chromiumSession.questionKeys?.invalidate()
            fallBackToWebKit(.chromiumFailed, detail: "the Chromium browser ended", ended: true)
        case .engineStopped:
            // The app quits: nothing reopens in WebKit, and the host hears no crash (``PageChromiumEvent/engineStopped``).
            chromiumSession.questionKeys?.invalidate()
            logger.info("page \(self.descriptor.id, privacy: .public) Chromium stopped for quit")
        case .openRequested(let url):
            openOutside(url, modifiers: [])
        case .filesDragged(let urls):
            filesDragged(urls)
        case .dragEnded(let dropped):
            chromiumDragEnded(dropped: dropped)
        case .userInput(let uptime, let press):
            chromiumUserInput(at: uptime, press: press)
        case .contextMenu(let request):
            showChromiumMenu(request)
        case .pasted:
            chromiumPasted()
        case .filesChosen(let urls):
            noteTouch()
            onFilesChosen?(urls)
        }
    }

    private func chromiumMessage(_ name: String, body: Any) {
        switch name {
        case PagePaintProbe.handlerName:
            notePainted()
        case PageTitleRowPress.handlerName:
            if let report = PageTitleRowPress.Report(body) { titleRowPressed(report) }
        case PageInputReadiness.handlerName:
            inputReadiness.receive(body)
        case ConsoleErrorCapture.handlerName:
            ConsoleErrorCapture(page: descriptor.id).record(body)
        case PageChromiumDocumentScripts.hostDropHandler:
            hostDropped()
        case PageChromiumDocumentScripts.pageDropHandler:
            pageDropped()
        case PageChromiumDocumentScripts.navigateHandler:
            guard let object = body as? [String: Any], let text = object["url"] as? String, let url = URL(string: text) else { return }
            var modifiers: NSEvent.ModifierFlags = []
            if object["command"] as? Bool == true { modifiers.insert(.command) }
            if object["shift"] as? Bool == true { modifiers.insert(.shift) }
            if object["option"] as? Bool == true { modifiers.insert(.option) }
            if object["control"] as? Bool == true { modifiers.insert(.control) }
            noteTouch()
            switch PageNavigation.policy(for: url, page: descriptor, userClicked: true, mainFrame: true, hook: onNavigate) {
            case .allow: if let chromiumSession { navigateChromium(chromiumSession) { $0.load(url) } }
            case .openExternal: openOutside(url, modifiers: modifiers)
            case .cancel: break
            }
        default:
            chromiumMessageHandlers[name]?(body)
        }
    }

    /// A drag of files from outside entered the Chromium page: the first one goes to the host when
    /// ``fileDrop`` takes it (as on the WebKit page), and the page script hands the drop over.
    private func filesDragged(_ urls: [URL]) {
        chromiumDragged = urls.isEmpty ? nil : (urls, now())
        chromiumDropConfirmed = nil
        let url = urls.first.flatMap { url in fileDrop.flatMap { $0.accepts(url) ? url : nil } }
        chromiumDragFile = url.map { ($0, now()) }
        chromiumSession?.bridge.evaluate("window.__cmuxHostDrop && window.__cmuxHostDrop(\(url != nil))")
    }

    /// The drag that entered the page ended natively. A drop on the page (AppKit's
    /// `performDragOperation` on the pane, with its event in dispatch) arms one page drop message;
    /// a drag that left or was cancelled clears what it entered with, so a later message from page
    /// script reports nothing.
    private func chromiumDragEnded(dropped: Bool) {
        guard dropped, chromiumDragged != nil else {
            chromiumDragged = nil
            chromiumDropConfirmed = nil
            return
        }
        chromiumDropConfirmed = (now(), NSApp?.currentEvent)
    }

    /// The page's drop of files: the files of the real drag that entered it, once, and only right
    /// after the pane's native drop of that drag (``chromiumDragEnded(dropped:)``). Page script can
    /// post this message at any time but cannot name a file or make a native drop, so with no drop
    /// the host saw (a drag still under way, left or cancelled), it reports nothing. A drop the host
    /// took (``fileDrop``, ``hostDropped()``) is not the page's and is not reported here.
    private func pageDropped() {
        guard let dragged = chromiumDragged else { return }
        guard let confirmed = chromiumDropConfirmed else {
            pageWindowDropped(dragged)
            return
        }
        chromiumDragged = nil
        chromiumDropConfirmed = nil
        guard chromiumDragFile == nil, now().timeIntervalSince(confirmed.at) < Self.chromiumDropConfirmation else { return }
        droppedEnteredAt = dragged.at
        droppedEvent = confirmed.event
        defer { (droppedEnteredAt, droppedEvent) = (nil, nil) }
        onFilesDropped?(dragged.urls)
    }

    /// The page's own window took the drop (Chromium's drag target, not the pane's relay): Chromium
    /// says a drag of files entered (`OnDragEnter`, ``PageChromiumEvent/filesDragged(_:)``) but CEF
    /// says nothing of its drop, so the relay's native confirmation never comes. Before, such a drop
    /// reported nothing, the chat never learned the files' paths, and the composer streamed every
    /// byte of them through the page (a 188 MB Finder recording took 128 s; Leo, 2026-11-22: "IT
    /// is literally coming from disk ... What are we loading it to!?"). It is
    /// taken as that drag's drop when the drag is over natively (``chromiumDragFinished``: the
    /// mouse is up and the drag pasteboard, which page script cannot write, still holds those
    /// files) within ``chromiumDropWindow`` of its entry. It carries no event, so the host records
    /// where the files are but never counts it as the person's gesture (``droppedOnPageWindow``).
    private func pageWindowDropped(_ dragged: (urls: [URL], at: Date)) {
        guard chromiumDragFile == nil, now().timeIntervalSince(dragged.at) < Self.chromiumDropWindow,
              chromiumDragFinished(dragged.urls) else {
            logger.info("page \(self.descriptor.id, privacy: .public) drop message with no native drop of its drag")
            return
        }
        chromiumDragged = nil
        droppedEnteredAt = dragged.at
        droppedOnPageWindow = true
        defer { (droppedEnteredAt, droppedOnPageWindow) = (nil, false) }
        onFilesDropped?(dragged.urls)
    }

    /// The one entry of a paste into the Chromium page (its Cmd-V as `CEFRuntime.routeKey` sees it,
    /// and our own menu's Paste): ``onPaste``, with the person's event in dispatch. A mouse click on
    /// the menu bar's Edit > Paste goes to Chromium's view without passing here.
    func chromiumPasted() {
        guard chromiumSession != nil else { return }
        onPaste?()
    }

    /// The page script handed a drop over. Only the file of a real drag the host took opens, once,
    /// and only soon after it entered: page script can post this message but cannot name a file.
    private func hostDropped() {
        guard let pending = chromiumDragFile else { return }
        chromiumDragFile = nil
        guard now().timeIntervalSince(pending.at) < Self.chromiumDropWindow, let fileDrop else { return }
        noteTouch()
        fileDrop.open(pending.url)
    }

    /// Opens a link that leaves the page as WebKit's policy does (``onOpenExternal`` or the shared rule).
    private func openOutside(_ url: URL, modifiers: NSEvent.ModifierFlags) {
        externalLinkModifiers = modifiers
        if let onOpenExternal { onOpenExternal(url) } else { LinkRouter.shared.open(url, modifiers: modifiers, from: self) }
    }

    /// Chromium's request for `url`, one of the page's dynamic paths: what the WebKit scheme handler
    /// answers (``PageSchemeHandler/dynamicResponse(to:source:)``, or a ranged source's byte range
    /// for `range`, ``PageSchemeHandler/rangedResponse(to:range:source:)``). A URL of another
    /// origin or outside the page's dynamic prefixes is a 404 that never reaches ``dynamicResources``.
    ///
    /// While the live web loop runs (``WebDevOverride``, ``PageChromiumHosting/setLivePages(_:)``), the
    /// shim sends every file of the page here: it is answered as WebKit answers it, from the dev
    /// server, then the overlay, then a web update, then the bundle, with the policy that source
    /// needs (a dev server's lets the page's HMR socket connect).
    func chromiumResource(_ url: URL, range: String? = nil) async -> PageChromiumResponse {
        guard let request = PageSchemeHandler.dynamicRequest(for: url, page: descriptor) else {
            // Pinned to the update this page's document loaded with, as a WebKit page is: one
            // document never mixes two builds' files.
            return await PageSchemeHandler.liveChromiumResponse(to: url, range: range, page: descriptor,
                                                                root: Self.servedRoot(for: descriptor), dynamicSource: dynamicResources,
                                                                pinnedIn: webViewIfLoaded)
        }
        if request.prefix == ChatFontChunkReader.prefix, descriptor.id.lowercased() == PageDescriptor.settings.id {
            guard request.path.count == 1, let name = request.path[0].removingPercentEncoding,
                  let bundled = Bundle.main.resourceURL.map(PageDescriptor.agentPaneResources(inAppResources:)) else {
                return .notFound
            }
            let update = if let webView = webViewIfLoaded {
                await WebBundleServedViews.shared.root(for: bundled, in: webView)
            } else {
                await WebBundleOverlay.shared.root(for: bundled)
            }
            let resolved = WebDevOverride.current.overlayRoot("agent-pane") ?? update
            let chunksDir = resolved.appendingPathComponent("chunks", isDirectory: true)
            guard let data = await chatFontCache.font(named: name, in: chunksDir) else { return .notFound }
            return PageChromiumResponse(status: 200, mimeType: "font/woff2", body: data)
        }
        if let ranged = dynamicResources as? any PageRangedResourceSource {
            return await PageSchemeHandler.rangedResponse(to: request, range: range, source: ranged)
        }
        return await PageSchemeHandler.dynamicResponse(to: request, source: dynamicResources)
    }

    /// The page's answer to `url` at once, when its dynamic source has one ready
    /// (``PageReadyResourceSource``); nil asks ``chromiumResource(_:range:)``.
    func readyChromiumResource(_ url: URL) -> PageChromiumResponse? {
        guard let ready = dynamicResources as? any PageReadyResourceSource,
              let request = PageSchemeHandler.dynamicRequest(for: url, page: descriptor) else { return nil }
        return PageSchemeHandler.readyResponse(to: request, source: ready)
    }

    /// `url`'s file of `page` at `root` for a Chromium page, including a browser tab without a
    /// page host. A dynamic path is a 404 here.
    /// `bundledOnly` keeps imports beside a document served directly by the shim, outside the live loop.
    public static func liveChromiumResource(_ url: URL, range: String?, page: PageDescriptor, root: URL,
                                           bundledOnly: Bool = false) async -> PageChromiumResponse {
        if PageArtifactFrame.parentIDs.contains(page.id.lowercased()), PageArtifactFrame.isFrame(url) {
            return PageSchemeHandler.chromiumResponse(PageSchemeHandler.artifactReply(url: url))
        }
        guard PageSchemeHandler.dynamicRequest(for: url, page: page) == nil else { return .notFound }
        if bundledOnly {
            guard let file = PageSchemeHandler.fileURL(for: url, page: page, root: root),
                  let body = await PageSchemeHandler.read(file) else { return .notFound }
            return PageSchemeHandler.chromiumResponse(PageSchemeHandler.reply(url: url, csp: page.csp,
                status: 200, mimeType: PageSchemeHandler.mimeType(forExtension: file.pathExtension), body: body))
        }
        return await PageSchemeHandler.liveChromiumResponse(to: url, range: range, page: page, root: root, dynamicSource: nil)
    }

    /// Runs `body` as an async function of `arguments` in the page's main world, in whichever engine
    /// shows it, and returns its JSON-compatible result (nil for an exception or no page): WebKit's
    /// `callAsyncJavaScript`, or a Chromium `Runtime.evaluate` of the same function.
    ///
    /// - Parameters:
    ///   - body: A function body; `return` gives the result, and each argument is a variable.
    ///   - arguments: Named JSON-compatible values (`NSNull` for null).
    /// - Returns: The returned value as Foundation JSON (`String`, `NSNumber`, arrays, dictionaries).
    public func callPageFunction(_ body: String, arguments: [String: Any] = [:], timeout: Duration = .seconds(5)) async -> Any? {
        guard let page = chromiumSession?.page else {
            guard let webView = webViewIfLoaded else { return nil }
            return try? await webView.callAsyncJavaScript(body, arguments: arguments, contentWorld: .page)
        }
        let names = arguments.keys.sorted()
        guard let values = try? JSONSerialization.data(withJSONObject: names.map { arguments[$0] ?? NSNull() }, options: [.fragmentsAllowed]),
              let list = String(data: values, encoding: .utf8) else { return nil }
        let expression = "(async function(\(names.joined(separator: ", "))) {\n\(body)\n}).apply(null, \(list))"
        guard let json = try? await page.devTools("Runtime.evaluate", params: ["expression": expression, "awaitPromise": true, "returnByValue": true], timeout: timeout),
              let object = ChromiumPageHostWire.object(json), object["exceptionDetails"] == nil,
              let result = object["result"] as? [String: Any] else { return nil }
        return result["value"]
    }

    /// Makes `edit` in the focused editable element of a Chromium page (``PageInputReadiness``).
    private static func apply(_ edit: PageInputReadiness.Edit, token: String?, expectedEpoch: Int?, in page: any PageChromiumPage) async -> Bool {
        let expression = "(function () {\n\(PageInputReadiness.editScript(edit, token: token, expectedEpoch: expectedEpoch))\n})()"
        guard let json = try? await page.devTools("Runtime.evaluate", params: ["expression": expression, "returnByValue": true]) else {
            return false
        }
        return ChromiumPageHostWire.evaluationIsTrue(json)
    }

    /// The readiness script's state now (``PageInputReadiness/refresh()``), as an evaluation's value: no binding call.
    private static func readinessState(in page: any PageChromiumPage) async -> String? {
        let params: [String: any Sendable] = ["expression": PageInputReadiness.stateExpression, "returnByValue": true]
        guard let json = try? await page.devTools("Runtime.evaluate", params: params) else { return nil }
        return ChromiumPageHostWire.evaluationString(json)
    }
}
