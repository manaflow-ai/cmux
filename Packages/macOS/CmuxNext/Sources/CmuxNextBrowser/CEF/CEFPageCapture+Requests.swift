import AppKit
import CmuxNextCompat
import Foundation

/// A page's getDisplayMedia() while cmux asks about it (``CEFPageCapture``).
@MainActor final class ScreenShareRequest {
    /// Chromium's prompt token.
    let token: Int32
    /// The page's site, as the bar shows it.
    let site: String
    weak var tab: CEFTab?
    /// Called once: true when the shim granted the request a source, false when it must be refused.
    private var answer: ((Bool) -> Void)?
    /// The bar's question or notice for it, while one shows.
    var prompt: BrowserPrompt?
    /// The notice it waits under while it waits on the helper's grant; nil otherwise.
    var stage: BrowserHelperGrantStage?
    /// Which of its notices may still answer: one replaced or taken away is answered `.cancel` and ignored.
    var notice = 0

    init(token: Int32, site: String, tab: CEFTab, answer: @escaping (Bool) -> Void) {
        self.token = token
        self.site = site
        self.tab = tab
        self.answer = answer
    }

    var isFinished: Bool { answer == nil }

    /// Answers Chromium once; later calls do nothing.
    func answer(granted: Bool) {
        guard let answer else { return }
        self.answer = nil
        answer(granted)
    }
}

extension CEFPageCapture {
    /// A page's screen share Chromium asks about (``isSupported``): the helper lists what can be shared and the
    /// person picks it, or the request waits on the helper's grant. `answer` gets true once the shim granted the
    /// request the pick (Chromium then opens the helper's capture), false when Chromium must refuse it. A build
    /// without a helper runs `inCmux` instead (the share asked and captured in cmux's process).
    func share(token: Int32, site: String, tab: CEFTab, inCmux: @escaping () -> Void, answer: @escaping (Bool) -> Void) {
        let request = ScreenShareRequest(token: token, site: site, tab: tab, answer: answer)
        requests[token] = request
        // task-owner: one page's request; ends when the person answers or the worker answers that it cannot
        Task {
            guard await foundHelper() != nil else {
                // Not one of this controller's requests after all: Chromium's request goes on in cmux.
                guard requests[token] === request else { return }
                requests.removeValue(forKey: token)
                return inCmux()
            }
            await begin(request)
        }
    }

    /// The App became active (its one `didBecomeActive` loop): the person may have come back from System Settings.
    /// One probe of the helper's grant while a page's share waits on it; nothing otherwise.
    package func appBecameActive() {
        guard !waitingOnGrant.isEmpty else { return }
        guard !probing else {
            probeAgain = true
            return
        }
        probing = true
        // task-owner: one probe for this activation; ends with the worker's answer
        Task { await probe() }
    }

    /// Chromium ended the request (the page went away or navigated, its renderer crashed, the tab closed; the shim's
    /// `DropDisplayCaptures`): its question leaves the bar.
    func forget(token: Int32) {
        guard let request = requests[token] else { return }
        settle(request, granted: false)
    }

    private func begin(_ request: ScreenShareRequest) async {
        guard !request.isFinished else { return }
        guard await startWorker(), let granted = await screenRecordingGranted() else { return refuse(request) }
        if granted { return await offerSources(request, justGranted: false) }
        // Before macOS ever asked for the helper, the bar asks first: macOS's own prompt comes only after the person's
        // Continue, so a reflexive Don't Allow in it never costs a trip to System Settings. Once macOS asked (it never
        // asks again), the grant is off by the person's choice: the bar gives the steps.
        wait(request, stage: askedMacOS ? .needed : .ask)
    }

    /// The picker: the person's pick is the grant (the shim mints its consent and continues Chromium's request).
    private func offerSources(_ request: ScreenShareRequest, justGranted: Bool) async {
        let answer = await sources()
        guard !request.isFinished, let tab = request.tab, let helper else { return settle(request, granted: false) }
        switch answer {
        case .listed(let sources) where !sources.isEmpty:
            let names = ScreenShareSourceNames(sources)
            let token = request.token
            request.notice += 1
            let notice = request.notice
            request.prompt = Self.ask(tab, .screenShareSources(helper: helper.name, sources: sources, justGranted: justGranted),
                                      origin: request.site) { [weak self, weak request] response in
                guard let self, let request, request.notice == notice else { return }
                request.prompt = nil
                guard case .source(let id) = response, let source = sources.first(where: { $0.id == id }),
                      let allow = shim?.allow else { return settle(request, granted: false) }
                let granted = id.withCString { id in names.label(of: source).withCString { allow(token, id, $0) } } == 1
                settle(request, granted: granted)
            }
        case .needsGrant:
            wait(request, stage: .stillOff)
        case .listed, .failed:
            refuse(request)
        }
    }

    /// The request waits on the helper's grant under `stage`'s notice (replacing the one it showed).
    private func wait(_ request: ScreenShareRequest, stage: BrowserHelperGrantStage) {
        guard !request.isFinished, let tab = request.tab, let helper else { return settle(request, granted: false) }
        let shown = request.prompt
        request.stage = stage
        request.notice += 1
        let notice = request.notice
        request.prompt = Self.ask(tab, .helperCaptureOff(helper: helper.name, stage: stage), origin: request.site) { [weak self, weak request] response in
            guard let self, let request, request.notice == notice else { return }
            request.prompt = nil
            switch (stage, response) {
            case (.ask, .accept):
                // task-owner: macOS's prompt for the helper, then the steps; ends with the worker's answer
                Task { await self.askMacOS(request) }
            case (_, .accept):
                // task-owner: the helper asks macOS, then System Settings opens; ends with the worker's answer
                Task { await self.openSettings(request, stage: stage) }
            default:
                settle(request, granted: false)
            }
        }
        // The old notice goes after the new one is queued, so the bar never shows the page's next question between;
        // its answer is ignored (`notice` moved on).
        if let shown, shown !== request.prompt { shown.respond(.cancel) }
    }

    private func askMacOS(_ request: ScreenShareRequest) async {
        let granted = await screenRecordingGranted(request: true)
        if granted != nil { askedMacOS = true }
        guard !request.isFinished else { return }
        if granted == true {
            stopWaiting(request)
            await offerSources(request, justGranted: true)
        } else {
            wait(request, stage: .needed)
        }
    }

    /// The steps' Open System Settings. The helper asks macOS first: that costs nothing when macOS already decided, and
    /// when its answer was reset (or a rebuilt DEV helper is new to it) it shows macOS's prompt and lists the helper in
    /// System Settings, so the steps never point at a list without it. The request stays held, under the same notice,
    /// until the person comes back. A worker that ended meanwhile (the helper was quit and reopened from System
    /// Settings) is started again first, so the ask is never skipped.
    private func openSettings(_ request: ScreenShareRequest, stage: BrowserHelperGrantStage) async {
        var granted: Bool?
        if await startWorker() { granted = await screenRecordingGranted(request: true) }
        if granted != nil { askedMacOS = true }
        guard !request.isFinished else { return }
        if granted == true {
            stopWaiting(request)
            return await offerSources(request, justGranted: true)
        }
        if let url = BrowserSystemCapture.screenRecording.settingsURL { _ = NSWorkspace.shared.openInForeground(url) }
        wait(request, stage: stage)
    }

    /// Refuses the page and says the helper did not start.
    private func refuse(_ request: ScreenShareRequest) {
        if let tab = request.tab, let helper, !request.isFinished {
            tab.enqueuePrompt(.helperCaptureOff(helper: helper.name, stage: .notRunning), origin: request.site) { _ in }
        }
        settle(request, granted: false)
    }

    /// The request no longer waits on the grant: its notice leaves the bar (its answer ignored).
    private func stopWaiting(_ request: ScreenShareRequest) {
        request.stage = nil
        request.notice += 1
        let shown = request.prompt
        request.prompt = nil
        shown?.respond(.cancel)
    }

    /// Ends the request: its question leaves the bar and Chromium gets `granted`.
    private func settle(_ request: ScreenShareRequest, granted: Bool) {
        if requests[request.token] === request { requests.removeValue(forKey: request.token) }
        stopWaiting(request)
        request.answer(granted: granted)
    }

    /// Puts `kind` in the tab's prompt bar: the prompt it queued, or nil when the tab is closed (`completion` then
    /// had the dismissal answer at once). The tab queues one prompt, at the end, or none.
    private static func ask(_ tab: CEFTab, _ kind: BrowserPromptKind, origin: String,
                            completion: @escaping (BrowserPromptResponse) -> Void) -> BrowserPrompt? {
        let queued = tab.pendingPrompts.count
        tab.enqueuePrompt(kind, origin: origin, completion: completion)
        return tab.pendingPrompts.count > queued ? tab.pendingPrompts.last : nil
    }

    // MARK: - The probe

    /// Whether the helper asked macOS for its Screen Recording, by this app (set once the worker answered the ask):
    /// macOS shows its prompt only the first time, and reads a refusal the same as never asked, so the app remembers it
    /// (per app, as the helper is). Never cleared: when macOS would ask again after all, the steps' Open System Settings
    /// asks it first (``openSettings(_:stage:)``).
    var askedMacOS: Bool {
        get { UserDefaults.standard.bool(forKey: Self.askedMacOSKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.askedMacOSKey) }
    }

    private static let askedMacOSKey = "browser.screenShare.helperScreenRecordingAsked"

    private var waitingOnGrant: [ScreenShareRequest] {
        requests.values.filter { $0.stage != nil }
    }

    /// One probe of the helper's grant (``appBecameActive()``). An activation that comes while a probe runs gets
    /// one more probe after it, never more.
    private func probe() async {
        // A worker that read the grant off keeps reading it off: a new process reads the new grant.
        if workerSawGrantOff { dropWorker() }
        var granted: Bool?
        if await startWorker() { granted = await screenRecordingGranted() }
        probes += 1
        let read = granted.map { $0 ? "on" : "off" } ?? "unread"
        logger.notice("probe \(self.probes, privacy: .public) of the helper's grant: \(read, privacy: .public)")
        // Requests still on the person's first question (Continue) wait for it, unless the grant came on anyway.
        for request in waitingOnGrant where request.stage != .ask || granted == true {
            switch granted {
            case true?:
                stopWaiting(request)
                // task-owner: the picker for one request that waited; ends when the person answers
                Task { await offerSources(request, justGranted: true) }
            case false?: wait(request, stage: .stillOff)
            case nil: refuse(request)
            }
        }
        probing = false
        if probeAgain {
            probeAgain = false
            appBecameActive()
        }
    }
}
