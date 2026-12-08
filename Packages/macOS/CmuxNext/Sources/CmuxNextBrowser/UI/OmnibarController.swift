import Foundation

/// Runs the omnibar state machine: reduces inputs in FIFO order, applies
/// the presentation, then runs effects. Inputs raised while a step runs
/// (a focus change caused by a commit) queue behind it, so the reducer is
/// never re-entered.
@MainActor final class OmnibarController {
    private(set) var state: OmnibarState
    let applier: OmnibarEffectApplier
    /// The resolver the reducer uses for Enter and Paste and Go.
    var resolver: () -> OmniboxResolver
    /// Rows for typed text as they become ready (the suggestion engine).
    var suggest: (OmniboxRequest) -> AsyncStream<OmniboxDelivery>
    /// The newest generation: work for an older one stops delivering.
    let gate = OmniboxGenerationGate()
    /// Rows of an extension keyword session for its text (the tab asks the
    /// extension through `chrome.omnibox`).
    var keywordSuggest: (_ extensionID: String, _ text: String) async -> [BrowserSuggestion] = { _, _ in [] }
    /// `began`, `ended`, `beep` and keyword session boundaries; queries run here.
    var onEffect: ((OmnibarEffect) -> Void)?
    /// After every step (bar and chip appearance).
    var onStep: (() -> Void)?
    /// Bench marks (`debug.omnibar_bench`): nil outside a bench run.
    var probe: ((String) -> Void)?
    /// The tab that preloads the default match (`BrowserOmniboxPreloading`, Chrome's omnibox
    /// preconnect and prerender); nil for a page that does not preload.
    private(set) weak var preloader: (any BrowserOmniboxPreloading)?
    /// The last request sent: an unchanged one (a caret move, a hover, or a
    /// post-background-open interaction) is not sent again.
    private(set) var lastPreload: OmnibarPreloadRequest?
    /// True while `lastPreload` has an active unended preload on `preloader`.
    private var preloadActive = false
    /// What the tab answered for `lastPreload` (`debug.omnibar`'s `preload`).
    private(set) var lastPreloadAction: OmniboxPreloadAction?
    /// The last end sent: the opened URL and whether the predictor learned from it (`debug.omnibar`).
    private(set) var lastPreloadEnd: (opened: URL?, learn: Bool)?
    /// The bound tab's last navigation timing read, as JSON (`debug.omnibar`'s `page_timing`).
    var debugPageTiming: String?
    /// A `page_timing` read runs: one at a time, so an older read never lands after a newer one.
    var debugPageTimingReading = false

    /// The omnibar now belongs to `tab`'s page: the page it leaves forgets an edit in progress unlearned.
    func setPreloader(_ tab: (any BrowserOmniboxPreloading)?) {
        guard tab !== preloader else { return }
        if preloadActive { preloader?.omniboxPreloadEnded(opened: nil, learn: false) }
        lastPreload = nil
        preloadActive = false
        preloader = tab
        debugPageTiming = nil
    }

    /// True while the applier writes: field notifications are its echo.
    private(set) var isApplying = false
    private var queue: [OmnibarInput] = []
    private var isRunning = false
    /// A tab switch's resting state that came while a step ran (`restore`): put back once the step ends.
    private var restoreAfterRun: (state: OmnibarState, forceChromeUpdate: Bool)?
    private var queryTask: Task<Void, Never>?
    /// Monotonic floor across tab switches so an older tab's late suggestion delivery can never match a restored tab's generation.
    private var nextGenerationFloor: UInt64 = 0

    init(
        field: any OmnibarFieldSurface,
        popup: any OmnibarPopupSurface,
        resolver: @escaping () -> OmniboxResolver,
        suggest: @escaping (OmniboxRequest) -> AsyncStream<OmniboxDelivery>
    ) {
        state = OmnibarState()
        applier = OmnibarEffectApplier(field: field, popup: popup)
        self.resolver = resolver
        self.suggest = suggest
    }

    #if DEBUG
    /// The newest inputs and the state each left (`debug.omnibar` `pointer.omnibar_trace`):
    /// names the input behind a wrong phase in a live check (cx-d0d.87).
    private(set) var trace: [String] = []
    private func note(_ line: String) {
        trace.append(line)
        if trace.count > 40 { trace.removeFirst() }
    }

    /// Suggestion deliveries as a count, so rows never push the focus and mouse inputs out.
    private static func traceLabel(_ input: OmnibarInput) -> String {
        switch input {
        case .suggestions(let generation, let rows): "suggestions(gen \(generation), \(rows.count) rows)"
        case .moreSuggestions(let generation, let rows, _): "moreSuggestions(gen \(generation), \(rows.count) rows)"
        default: String(describing: input)
        }
    }
    #endif

    /// Reduces `input`. Returns whether it was handled (keys: false lets
    /// the field editor run its default). An input sent while a step runs
    /// is queued and reports false.
    @discardableResult
    func send(_ input: OmnibarInput) -> Bool {
        guard !isRunning else {
            #if DEBUG
            note("queued (applying \(isApplying)): \(Self.traceLabel(input))")
            #endif
            queue.append(input)
            return false
        }
        isRunning = true
        defer { isRunning = false }
        let handled = step(input)
        putRestored()
        while !queue.isEmpty {
            step(queue.removeFirst())
            putRestored()
        }
        return handled
    }

    /// Puts back a resting state another tab left (`BrowserChromeTabState`): no input, no effects;
    /// the field and the bar show it at once. Any non-idle state is normalized to resting so a tab
    /// switch never drops the restore and leaves another tab's omnibar text on screen. A switch made
    /// by an omnibar step (a "switch to tab" row) puts it back when that step ends, and the leaving
    /// tab's queued inputs are dropped.
    func restore(_ resting: OmnibarState, forceChromeUpdate: Bool = false) {
        let normalized = restingState(from: resting)
        guard !isRunning else {
            queue.removeAll()
            restoreAfterRun = (normalized, forceChromeUpdate || (restoreAfterRun?.forceChromeUpdate ?? false))
            return
        }
        put(normalized, forceChromeUpdate: forceChromeUpdate)
    }

    /// Ends any active edit, cancels in-flight queries, dismisses the suggestion card, and returns
    /// the exact resting state to save for the leaving tab. Safe even when called re-entrantly while
    /// a reducer step is running (e.g. a Switch to Tab row click or Enter).
    @discardableResult
    func endEditingForTabSwitch() -> OmnibarState {
        if !isRunning, state.hasFocus {
            send(.focusLost)
        }
        queryTask?.cancel()
        queryTask = nil
        if isRunning {
            let (resting, effects) = restingStateWithEffects(from: state)
            if preloadActive {
                preloader?.omniboxPreloadEnded(opened: nil, learn: false)
                preloadActive = false
            }
            lastPreload = nil
            queue.removeAll()
            for effect in effects {
                if case .keywordEnded = effect { onEffect?(effect) }
            }
            if restoreAfterRun == nil { restoreAfterRun = (resting, false) }
            return resting
        }
        if isAlreadyResting(state) { return state }
        let resting = restingState(from: state)
        if resting != state {
            state = resting
            nextGenerationFloor = max(nextGenerationFloor, state.generation)
            gate.begin(state.generation)
            isApplying = true
            applier.apply(OmnibarPresentation(state))
            isApplying = false
            onStep?()
        }
        return resting
    }

    /// True when the controller is completely idle, empty, and has no in-flight work or popup residue.
    var isCleanEmptyIdle: Bool {
        !isRunning && queryTask == nil && isAlreadyResting(state)
            && state.pageURL == nil && state.retainedText == nil && state.keyword == nil
    }

    /// Fast O(1) check avoiding state copy & equality scans on already-idle tab switches.
    private func isAlreadyResting(_ source: OmnibarState) -> Bool {
        source.phase == .idle && source.popup == .init() && source.mouse == nil && source.doubleClickWord == nil
            && !source.elided && source.undo.isEmpty && source.redo.isEmpty && source.lastEditKind == nil
            && source.edit == .init()
    }

    /// Normalizes any `OmnibarState` into a resting `.idle` snapshot with no open popup or mouse press.
    private func restingState(from source: OmnibarState) -> OmnibarState {
        restingStateWithEffects(from: source).state
    }

    private func restingStateWithEffects(from source: OmnibarState) -> (state: OmnibarState, effects: [OmnibarEffect]) {
        var resting: OmnibarState
        var effects: [OmnibarEffect] = []
        if source.hasFocus {
            let stepResolver = resolverForInput?(.focusLost) ?? resolver()
            let transition = OmnibarReducer.reduce(source, .focusLost, resolver: stepResolver)
            resting = transition.state
            effects = transition.effects
        } else if case .committing = source.phase {
            resting = OmnibarState(pageURL: source.pageURL)
            resting.showsFullURLs = source.showsFullURLs
            resting.generation = source.generation
        } else {
            resting = source
        }
        resting.popup = .init()
        resting.mouse = nil
        resting.doubleClickWord = nil
        resting.elided = false
        resting.edit = .init()
        resting.undo = []
        resting.redo = []
        resting.lastEditKind = nil
        return (resting, effects)
    }

    /// A restore made inside a step goes back before the inputs queued after it (they are the new tab's).
    /// Always forces `onStep?()` because `step(_:)` deferred its chrome update to this point.
    private func putRestored() {
        guard let pending = restoreAfterRun else { return }
        restoreAfterRun = nil
        put(pending.state, forceChromeUpdate: true)
    }

    private func put(_ resting: OmnibarState, forceChromeUpdate: Bool = false) {
        queryTask?.cancel()
        queryTask = nil
        var restored = resting
        nextGenerationFloor = max(nextGenerationFloor, restored.generation) &+ 1
        restored.generation = nextGenerationFloor
        var comparable = restored
        comparable.generation = state.generation
        let unchanged = comparable == state
        state = restored
        gate.begin(state.generation)
        guard !unchanged || forceChromeUpdate else { return }
        if !unchanged {
            isApplying = true
            applier.apply(OmnibarPresentation(state))
            isApplying = false
        }
        onStep?()
    }

    /// The query in flight, if any (tests settle on it): it ends after the
    /// query's last delivery reached the reducer.
    var pendingQuery: Task<Void, Never>? { queryTask }

    /// Optional input-aware resolver override (lets `AddressBarView` skip synchronous Chromium extension
    /// keyword lookups on inputs that cannot start a keyword session, such as focus or page URL updates).
    var resolverForInput: ((OmnibarInput) -> OmniboxResolver)?

    @discardableResult
    private func step(_ input: OmnibarInput) -> Bool {
        probe?("step.begin")
        defer { probe?("step.end") }
        let popupWasOpen = state.isPopupOpen
        let transition = OmnibarReducer.reduce(state, input, resolver: resolverForInput?(input) ?? resolver())
        #if DEBUG
        let next = transition.state
        note("\(Self.traceLabel(input)) -> \(next.phase) elided \(next.elided) \(next.fieldText.debugDescription) \(next.edit.selection)")
        #endif
        state = transition.state
        nextGenerationFloor = max(nextGenerationFloor, state.generation)
        gate.begin(state.generation)
        isApplying = true
        applier.apply(OmnibarPresentation(state))
        isApplying = false
        // The edit ends before its effects load the page: the predictor learns the opened URL first, and
        // Enter's navigation then activates a prerender of it.
        preload(after: input, effects: transition.effects, popupWasOpen: popupWasOpen)
        for effect in transition.effects { run(effect) }
        if restoreAfterRun == nil { onStep?() }
        return transition.handled
    }

    /// Chrome's `OnTextChanged` / `OnOmniboxOpenedUrl` for the tab's preloader (`OmnibarPreloadRequest`).
    private func preload(after input: OmnibarInput, effects: [OmnibarEffect], popupWasOpen: Bool) { // perf-hot: 2ms omnibar-key (every typed key)
        guard let preloader else { return }
        if let ending = OmnibarPreloadRequest.ending(effects, input: input, popupWasOpen: popupWasOpen) {
            if preloadActive || ending.opened != nil {
                preloader.omniboxPreloadEnded(opened: ending.opened, learn: ending.learn)
                lastPreloadEnd = ending
            }
            preloadActive = false
            if state.phase != .editing { lastPreload = nil }
            return
        }
        if state.phase != .editing {
            if preloadActive {
                // The edit ended with no end effect: Escape reverted the typed text (Chromium's OnRevert counts
                // every match as missed), or the field left editing some other way (forgotten unlearned).
                preloader.omniboxPreloadEnded(opened: nil, learn: input == .key(.escape))
                preloadActive = false
            }
            lastPreload = nil
            return
        }
        guard let request = OmnibarPreloadRequest.current(state), request != lastPreload else { return }
        lastPreload = request
        preloadActive = true
        lastPreloadAction = preloader.omniboxPreload(text: request.text, matches: request.matches)
    }

    private func run(_ effect: OmnibarEffect) {
        switch effect {
        case .query(let generation, let text):
            queryTask?.cancel()
            let deliveries = suggest(OmniboxRequest(text: text, generation: generation, gate: gate))
            queryTask = Task { [weak self] in
                for await delivery in deliveries {
                    guard !Task.isCancelled else { return }
                    switch delivery {
                    case .local(let rows): self?.send(.suggestions(generation: generation, rows: rows))
                    case .more(let rows, let capacity): self?.send(.moreSuggestions(generation: generation, rows: rows, capacity: capacity))
                    }
                }
            }
        case .keywordInput(let extensionID, let text, let generation):
            queryTask?.cancel()
            let suggest = keywordSuggest
            queryTask = Task { [weak self] in
                let rows = await suggest(extensionID, text)
                guard !Task.isCancelled else { return }
                self?.send(.suggestions(generation: generation, rows: rows))
            }
            onEffect?(effect)
        case .cancelQuery:
            queryTask?.cancel()
            queryTask = nil
        case .beep, .began, .ended, .openedInBackground, .keywordOpenedInBackground, .deleteSuggestion, .typedNavigation, .typedHTTPSUpgrade, .hostTypoFixed, .copyAnswer, .keywordStarted, .keywordEnded:
            onEffect?(effect)
        }
    }
}
