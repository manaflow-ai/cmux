public import AppKit
public import CmuxHomeCore
import CmuxHomeRender

/// Meet Chief on the Chief chat, as rows of the chat itself (``HomeChiefOnboardingRows``): the host shows the state
/// of the app's ``ChiefOnboarding`` here and runs the clicks it reports (``onChiefOnboarding``). There is no
/// onboarding view: Chief's greeting, the model pill, the starter prompts, the ways to connect an agent and each
/// setup failure are rows of the same virtualized list as the messages (`HomeStore.setIntroRows`), and that list
/// starts under the header while it is shorter than the pane (`topAlignsShortRows`). So the intro, the picker open
/// or closed, the first message and the chat after it are one screen: the first message is one more row under the
/// rows already there, and none of them moves (user 2026-12-08).
///
/// The rows stay once the person started chatting under them (they are the chat's history then; the pill still opens
/// the picker and a prompt still sends), and go when Meet Chief ends with nothing sent.
extension HomeNativeTranscriptView {
    /// What the view keeps of Meet Chief between the host's states.
    struct ChiefIntro {
        /// The state Meet Chief shows now; nil: it does not show.
        var live: HomeChiefOnboardingState?
        /// The rows kept after it ended over a chat the person started.
        var kept: HomeChiefOnboardingRows?
        /// The greeting's id prefix for this showing.
        var prefix: String?
        /// The failure whose prompt was copied last.
        var copied: String?
        /// The message Meet Chief holds is still in the message box (it goes from there): no held row shows.
        var heldInField = false
        /// A message went through Meet Chief in this view.
        var sent = false
        /// The lab's ink for the chat's look (the picker, the DEV bar, the harness marks).
        var ink: HomeChiefOnboardingInk?
        var wasKey = false
    }

    /// Shows Meet Chief at `state`, or ends it (nil). A new state changes its rows in place.
    /// - Parameter state: What Meet Chief shows, nil for none.
    public func showChiefOnboarding(_ state: HomeChiefOnboardingState?) {
        let was = chiefIntro.live
        if let state {
            if was == nil {
                // A new showing: rows kept from an earlier one give way, and the greeting takes the stored messages'
                // ids unless the chat already keeps a greeting.
                if chiefIntro.kept != nil { homeStore.setIntroRows([], author: HomeIntroRow.cardAuthor, in: conversationID) }
                chiefIntro.kept = nil
                chiefIntro.sent = false
                chiefIntro.heldInField = false
                chiefIntro.prefix = homeStore.holdsMessage(clientID: HomeChiefOnboardingRows.keptPrefix + "0", in: conversationID)
                    ? HomeChiefOnboardingRows.againPrefix : HomeChiefOnboardingRows.keptPrefix
            }
            if state.setup.failures != was?.setup.failures { chiefIntro.copied = nil }
            chiefIntro.live = state
        } else if let was {
            // `heldInField` stays: the held message can go after Meet Chief ended (the greeting is kept first), and
            // it still goes from the box. `sendChiefOnboardingHeld` and a new showing clear it.
            chiefIntro.live = nil
            if chiefIntro.sent || homeStore.hasMessagesUnderIntroRows(in: conversationID) {
                var kept = chiefIntroBuilder(was)
                kept.keptGreeting = was.greeting
                kept.kept = true
                kept.state.held = nil
                // What the check found stays as it stood: a failure that came or went later moves no message.
                chiefIntro.kept = kept
            }
        }
        applyChiefIntroRows()
        updateFirstRun()
        needsLayout = true
    }

    private func chiefIntroBuilder(_ state: HomeChiefOnboardingState) -> HomeChiefOnboardingRows {
        var builder = HomeChiefOnboardingRows(state: state)
        builder.greetingPrefix = chiefIntro.prefix ?? HomeChiefOnboardingRows.keptPrefix
        builder.copied = chiefIntro.copied
        builder.system = Self.systemLine
        if chiefIntro.heldInField { builder.state.held = nil }
        return builder
    }

    /// The rows on screen now: Meet Chief's, or the ones kept after it; nil for none. Kept rows follow the engine
    /// and the permission mode (the pill names what runs now) and nothing else.
    var chiefIntroRows: HomeChiefOnboardingRows? {
        if let live = chiefIntro.live { return chiefIntroBuilder(live) }
        guard var kept = chiefIntro.kept else { return nil }
        if let picker = chiefPickerState {
            kept.state.engine = picker.engine
            kept.state.mode = picker.mode
        }
        kept.copied = chiefIntro.copied
        return kept
    }

    /// Puts the rows in the chat (or takes them out), with the harness marks they name.
    func applyChiefIntroRows() {
        let rows = chiefIntroRows
        let dark = chiefIntro.ink?.isDark ?? true
        if rows != nil { registerChiefIntroIcons() }
        if transcript.topAlignsShortRows != (rows != nil) { needsLayout = true }  // the setup card gives way to the rows
        transcript.topAlignsShortRows = rows != nil
        // Until a message goes the rows start right under the header's cards; from then on they keep their place
        // (the DEV bar goes away with Meet Chief, and nothing on screen moves for it).
        transcript.holdsShortRowsTop = rows != nil && (chiefIntro.live == nil || chiefIntro.sent)
        let chief = transcript.conversationSummary?.participants.first { $0.agentClass == .chief }?.id
        homeStore.setIntroRows(rows?.rows(dark: dark) ?? [], author: chief ?? HomeIntroRow.cardAuthor, in: conversationID)
        if let dev = chiefDevBar {
            let shows = chiefIntro.live != nil
            if dev.isHidden == shows {
                dev.isHidden = !shows
                needsLayout = true
            }
            dev.show(style: .current, simulated: chiefIntro.live?.setup.simulated ?? false)
        }
    }

    /// "macOS 27.0 (arm64)".
    static let systemLine: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return "macOS \(version.majorVersion).\(version.minorVersion)" + (version.patchVersion > 0 ? ".\(version.patchVersion)" : "") + " (\(arch))"
    }()

    // MARK: Clicks

    /// A click on an element of one of the rows' cards.
    func chiefIntroClicked(row: String, element: String) {
        guard let rows = chiefIntroRows, let target = rows.target(element) else { return }
        let live = chiefIntro.live != nil
        if case .copyPrompt = target {} else if chiefIntro.copied != nil {
            chiefIntro.copied = nil
            applyChiefIntroRows()
        }
        switch target {
        case .picker: toggleChiefPicker()
        case .starter(let index):
            guard let text = HomeChiefOnboardingRows.starter(index) else { return }
            if live {
                chiefIntro.sent = true
                onChiefOnboarding(.send(text))
            } else {
                sendChiefOnboardingHeld(text)
            }
        // Kept rows too: the pick is the engine's, as a pick in the picker is.
        case .particle: onChiefOnboarding(.engine(harness: HomeChiefOnboardingEngine.particle, model: nil))
        case .connect(let harness): onChiefOnboarding(.connect(harness))
        case .copyPrompt(let id):
            guard let failure = rows.state.setup.failures.first(where: { $0.id == id }) else { return }
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(HomeChiefFixPrompt.prompt(for: failure, system: Self.systemLine), forType: .string)
            chiefIntro.copied = id
            applyChiefIntroRows()
            NSAccessibility.post(element: transcript, notification: .announcementRequested,
                                 userInfo: [.announcement: HomeChiefOnboardingStrings.copied])
        case .retry: if live { onChiefOnboarding(.recheck) }
        }
    }

    /// A click on Meet Chief or its picker: the host runs it.
    func chiefOnboardingClicked(_ action: HomeChiefOnboardingAction) {
        onChiefOnboarding(action)
    }

    // MARK: The first message

    /// A message sent from the box while Meet Chief shows and its startup check has answered: Meet Chief holds it
    /// in the box (true), keeps Chief's greeting in the chat, and sends it from there a moment later
    /// (``sendChiefOnboardingHeld(_:)``), so the message leaves the box once, as every message does, and lands under
    /// the rows. False: no Meet Chief, the check runs (the first one or a retry: ``chiefOnboardingAnswered(_:)``
    /// takes the message and shows it as sent, since the wait can be long), or the message is the one going out.
    func chiefOnboardingHolds(_ text: String) -> Bool {
        guard !sendsChiefOnboardingHeld, let live = chiefIntro.live, live.setup.phase != .checking, !live.setup.rechecking else { return false }
        guard !chiefIntro.heldInField else { return true }  // a second Return while the first is on its way
        chiefIntro.heldInField = true
        chiefIntro.sent = true
        onChiefOnboarding(.send(text))
        return true
    }

    /// A message sent from the box while the startup check still runs: Meet Chief takes it (true, and the box
    /// clears), shows it as sent under its rows, and sends it on when the check answers. False sends it as usual.
    func chiefOnboardingAnswered(_ text: String) -> Bool {
        guard !sendsChiefOnboardingHeld, chiefIntro.live != nil else { return false }
        chiefIntro.sent = true
        onChiefOnboarding(.send(text))
        return true
    }

    /// Sends `text` to the Chief as the person's own message: the one Meet Chief held, or a prompt clicked under
    /// Chief's messages. What the person typed in the box meanwhile stays there.
    /// - Parameter text: The message.
    public func sendChiefOnboardingHeld(_ text: String) {
        // Held in the box: it goes from there, and nothing is put back.
        let inField = chiefIntro.heldInField && transcript.draftText == text
        chiefIntro.heldInField = false
        let typed = inField ? "" : transcript.draftText
        sendsChiefOnboardingHeld = true
        if !inField || transcript.draftText != text { transcript.setDraft(text) }
        let refused = transcript.sendDraft()
        sendsChiefOnboardingHeld = false
        // Refused (the transcript is not ready): the text stays in the box for the person to send.
        if refused == nil, !typed.isEmpty { transcript.setDraft(typed) }
        transcript.focusPrimaryInputForTyping()
    }

    // MARK: Coming back to cmux

    /// The person came back to cmux while Meet Chief shows a Mac with nothing connected or a failure (after a
    /// sign-in or an install elsewhere): the startup check runs again.
    func chiefIntroWindowStateChanged() {
        let isKey = window?.isKeyWindow ?? false
        defer { chiefIntro.wasKey = isKey }
        guard isKey, !chiefIntro.wasKey, let live = chiefIntro.live, !live.setup.simulated,
              live.needsConnection || !live.setup.failures.isEmpty else { return }
        onChiefOnboarding(.recheck)
    }

    // MARK: The look

    /// The chat's palette changed: the ink of the picker and the DEV bar, and the harness marks in the rows.
    func applyChiefIntroColors(bubbles: HomePalette) { // theme-scoped
        let ink = HomeChiefOnboardingInk.matching(NSColor(cgColor: bubbles.incomingBubble.cgColor) ?? .clear)
        let changed = ink.isDark != chiefIntro.ink?.isDark
        chiefIntro.ink = ink
        chiefDevBar?.applyInk(ink)
        // The chat's own page under the bar: rows scroll under it, as under the header.
        chiefDevBar?.layer?.backgroundColor = bubbles.background.cgColor
        if changed, chiefIntroRows != nil { applyChiefIntroRows() }
        refreshChiefPicker()
    }

    /// Draws each offered harness's mark in the chat's look for the rows that name it (a row draws off the main
    /// thread, from a picture).
    private func registerChiefIntroIcons() {
        guard let ink = chiefIntro.ink, chiefIntroIconsDark != ink.isDark else { return }
        chiefIntroIconsDark = ink.isDark
        for harness in HomeChiefOnboardingEngine.offered.map(\.id) {
            guard let picture = Self.chiefIntroIcon(harness, ink: ink) else { continue }
            transcript.setIntroIcon(picture, named: HomeChiefOnboardingRows.icon(harness, dark: ink.isDark))
        }
    }

    private static func chiefIntroIcon(_ harness: String, ink: HomeChiefOnboardingInk) -> CGImage? {
        let side: CGFloat = 20, pixels = 60
        guard let image = HomeChiefHarnessMark.image(for: harness, side: side, dark: ink.isDark),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        if image.isTemplate {
            // A mono mark is a template: it takes the ink's text colour.
            context.setBlendMode(.sourceIn)
            context.setFillColor(ink.text.cgColor)
            context.fill(rect)
        }
        return context.makeImage()
    }

    // MARK: The DEV bar

    func wireChiefDevBar() {
        guard let dev = chiefDevBar else { return }
        dev.isHidden = true
        dev.onStyle = { [weak self] style in self?.chooseChiefPickerStyle(style) }
        dev.onSimulate = { [weak self] simulation in self?.onChiefOnboarding(.simulate(simulation)) }
        dev.show(style: .current, simulated: false)
        addSubview(dev, positioned: .below, relativeTo: noticeLabel)
    }

    /// The DEV bar picked a layout: the picker opens in it, so two layouts compare in two clicks.
    func chooseChiefPickerStyle(_ style: HomeChiefPickerStyle) {
        HomeChiefPickerStyle.current = style
        chiefDevBar?.show(style: style, simulated: chiefIntro.live?.setup.simulated ?? false)
        if window != nil { openChiefPicker(in: style) }
    }

    /// Control-Option-1 to 4 pick a picker layout while Meet Chief or the picker is on screen (dev builds).
    func takeChiefPickerStyleKey(_ event: NSEvent) -> Bool {
        guard chiefDevBar != nil, chiefPicker.isOpen || chiefIntro.live != nil,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock]) == [.control, .option],
              let style = Self.chiefPickerStyleKeys[event.keyCode] else { return false }
        chooseChiefPickerStyle(style)
        return true
    }

    private static let chiefPickerStyleKeys: [UInt16: HomeChiefPickerStyle] = [18: .concentric, 19: .menu, 20: .split, 21: .lens]

    /// Places the DEV bar under the header (and anything pinned there), inset like Chief's bubbles.
    /// - Parameter top: Where it starts.
    /// - Returns: Its bottom edge, nil while it does not show.
    func layoutChiefDevBar(top: CGFloat) -> CGFloat? {
        guard let dev = chiefDevBar, !dev.isHidden else { return nil }
        let inset: CGFloat = 20
        let width = max(0, bounds.width - 2 * inset)
        let frame = CGRect(x: inset, y: top, width: width, height: dev.height(for: width))
        if dev.frame != frame { dev.frame = frame }
        return frame.maxY
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Meet Chief is on screen (capture scenes settle on it).
    public var debugChiefOnboardingShown: Bool {
        chiefIntro.live != nil && window != nil && homeStore.hasIntroRows(in: conversationID)
    }
    /// The state Meet Chief shows, nil for none.
    public var debugChiefOnboardingState: HomeChiefOnboardingState? { chiefIntro.live }
    /// The rows Meet Chief (or what is kept of it) shows now, top to bottom.
    public var debugChiefIntroRows: [HomeIntroRow] { chiefIntroRows?.rows(dark: chiefIntro.ink?.isDark ?? true) ?? [] }
    /// `debug.home.drive` {action: chief_intro, simulate, row, element}: previews a startup state as the DEV bar's
    /// Simulate menu does (`simulate`: a ``HomeChiefOnboardingSimulation`` name), clicks an element of a row's card
    /// as a click on it does (`row`, `element`), and answers what Meet Chief shows now: its rows, each failure with
    /// its sentence and the prompt its button copies, and whether the picker is open. A preview or a click shows in
    /// the next answer (the host's state arrives in a later main-thread turn).
    public func debugChiefIntro(simulate: String?, row: String?, element: String?) -> [String: Any] {
        if let preset = simulate.flatMap(HomeChiefOnboardingSimulation.init(rawValue:)) { onChiefOnboarding(.simulate(preset)) }
        if let row, let element { chiefIntroClicked(row: row, element: element) }
        let rows = chiefIntroRows
        let failures: [[String: Any]] = (rows?.state.setup.failures ?? []).map {
            ["id": $0.id, "sentence": HomeChiefOnboardingRows.sentence($0), "facts": $0.facts(system: Self.systemLine),
             "prompt": HomeChiefFixPrompt.prompt(for: $0, system: Self.systemLine)]
        }
        return ["shown": chiefIntro.live != nil, "kept": chiefIntro.kept != nil, "rows": debugChiefIntroRows.map(\.id),
                "shape": rows.map { "\($0.shape)" } ?? "", "rechecking": rows?.state.setup.rechecking ?? false,
                "simulated": rows?.state.setup.simulated ?? false, "pickerOpen": chiefPicker.isOpen, "copied": chiefIntro.copied ?? "",
                "simulations": HomeChiefOnboardingSimulation.allCases.map(\.rawValue), "failures": failures,
                "layout": transcript.debugGeometry().merging(["rowsTopClearance": Double(transcript.rowsTopClearance)]) { $1 }]
    }
    #endif
}
