import AppKit
import CmuxNextDesign
import CmuxNextHomeModel

/// Meet Chief as a conversation (the lab's inline variant, Lucas 2026-12-08: "more interactable via text
/// messages"): each step before the current one stays as Chief's messages, then the person's answer in a sent
/// bubble, as the lab draws them; the current step's messages, card and pills come last. The answer is what the
/// person typed in the message box, or the line Continue sends for them ("Sounds good, let's pick a harness.").
extension HomeChiefOnboardingCard {
    /// One answered step: Chief's message and question, then the person's answer.
    struct Exchange {
        var step: ChiefOnboardingStep
        var message: HomeChiefOnboardingBubble
        var ask: HomeChiefOnboardingBubble
        var answer: HomeChiefOnboardingBubble
        var views: [HomeChiefOnboardingBubble] { [message, ask, answer] }
    }

    /// A typed message the current step could not use, and Chief's reply to it.
    struct Retry {
        var sent: HomeChiefOnboardingBubble
        var reply: HomeChiefOnboardingBubble
        var views: [HomeChiefOnboardingBubble] { [sent, reply] }
    }

    /// The lab's `.imsg-group.is-past`: an answered step's Chief messages fade back a little.
    static let pastAlpha: CGFloat = 0.92

    /// Rebuilds the answered steps for `state`: one exchange per step before the current one.
    func rebuildHistory(for state: HomeChiefOnboardingState) {
        let answered = Array(ChiefOnboardingStep.allCases.prefix(state.index))
        guard history.map(\.step) != answered else {
            for exchange in history { exchange.answer.text = answer(for: exchange.step, state: state) }
            return
        }
        for exchange in history { exchange.views.forEach { $0.removeFromSuperview() } }
        history = answered.map { step in
            let message = HomeChiefOnboardingBubble(), ask = HomeChiefOnboardingBubble(), reply = HomeChiefOnboardingBubble(outgoing: true)
            message.hasTail = false
            message.text = HomeChiefOnboardingStrings.message(step)
            ask.text = HomeChiefOnboardingStrings.ask(step)
            reply.text = answer(for: step, state: state)
            for bubble in [message, ask] { bubble.alphaValue = Self.pastAlpha }
            for bubble in [message, ask, reply] {
                bubble.applyScale(scale)
                addSubview(bubble, positioned: .below, relativeTo: self.bubble)
            }
            return Exchange(step: step, message: message, ask: ask, answer: reply)
        }
        // Answers of steps after the current one are gone (Back).
        for step in replies.keys where !answered.contains(step) { replies[step] = nil }
    }

    /// The person's answer to `step`: what they typed, else the line Continue sends.
    func answer(for step: ChiefOnboardingStep, state: HomeChiefOnboardingState) -> String {
        if let typed = replies[step] { return typed }
        switch step {
        case .meet: return HomeChiefOnboardingStrings.meetReply
        case .harness:
            let engine = state.engine
            let id = engine?.harness ?? ChiefBackend.claude.id
            let title = engine?.harnesses.first { $0.id == id }?.title ?? HomeChiefOnboardingEngine.offered.first { $0.id == id }?.title ?? id
            return HomeChiefOnboardingStrings.harnessReply(harness: title, model: Self.shortModel(engine), autoRoute: state.autoRoute)
        case .customize: return state.chiefName
        }
    }

    /// The model as the answer names it: the popup's title ("Opus 5.5"). Only a
    /// "Default (Opus 5.5)" item (a pinned FFI older than the standing rows) is cut to "Opus 5.5", so a model
    /// named "Opus (1M context)" keeps its name.
    static func shortModel(_ engine: HomeChiefOnboardingEngine?) -> String {
        guard let engine else { return "" }
        let title = engine.modelTitle
        if engine.model == nil, let open = title.firstIndex(of: "("), title.hasSuffix(")") {
            let inner = title[title.index(after: open)..<title.index(before: title.endIndex)]
            if !inner.isEmpty { return String(inner) }
        }
        return title
    }

    // MARK: Typed answers

    /// A message typed in the box while the card shows, as the step's answer: on meet it goes on; on the harness
    /// step a harness's name picks it and goes on once it is set up (anything else asks again); on customize it is Chief's new name.
    /// Returns whether the card took it (always, while it shows: nothing typed here goes to the Chief).
    func takeAnswer(_ text: String) -> Bool {
        guard let state else { return false }
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return false }
        switch state.step {
        case .meet:
            replies[.meet] = typed
            onAction(.next)
        case .harness:
            guard let id = Self.harness(named: typed) else {
                addRetry(typed, reply: HomeChiefOnboardingStrings.harnessUnknown)
                return true
            }
            replies[.harness] = typed
            if id != state.engine?.harness { onAction(.harness(id)) }
            // A harness not set up stays on this step with its setup rows, as Continue waits for it.
            if state.engine?.isReady(id) != false { onAction(.next) }
        case .customize:
            let name = Self.name(from: typed)
            guard !name.isEmpty else { return true }
            nameField.stringValue = name
            avatar.show(name: name)
            if name != state.chiefName { onAction(.rename(name)) }
        }
        return true
    }

    /// The offered harness a typed answer names ("codex", "use opencode", "Gemini"), nil for none. Whole
    /// words only: "octopus" or "open the code" names no harness, so no answer picks one by chance.
    static func harness(named text: String) -> String? {
        let words = Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let names: [(id: String, words: [String])] = [
            (HomeChiefOnboardingEngine.opencode, ["opencode"]),
            (HomeChiefOnboardingEngine.antigravity, ["antigravity", "agy", "gemini", "google"]),
            (ChiefBackend.codex.id, ["codex", "openai", "gpt"]),
            (ChiefBackend.claude.id, ["claude", "anthropic", "opus", "sonnet"]),
        ]
        return names.first { entry in entry.words.contains { words.contains($0) } }?.id
    }

    /// The name in a typed answer ("Call me Jarvis" → "Jarvis"), at most 24 characters (the lab's field).
    static func name(from text: String) -> String {
        var name = text
        for lead in ["call yourself ", "call you ", "call me ", "your name is ", "name you ", "you are ", "you're "] {
            if let range = name.range(of: lead, options: [.caseInsensitive, .anchored]) { name.removeSubrange(range) }
        }
        name = name.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return String(name.prefix(24))
    }

    /// A typed message the step could not use: it shows as sent, and Chief answers it under it, once per message.
    func addRetry(_ typed: String, reply text: String) {
        let sent = HomeChiefOnboardingBubble(outgoing: true), reply = HomeChiefOnboardingBubble()
        sent.text = typed
        reply.text = text
        for view in [sent, reply] {
            view.applyScale(scale)
            addSubview(view, positioned: .below, relativeTo: surface)
        }
        retries.append(Retry(sent: sent, reply: reply))
        applyStoredColors()
        invalidateIntrinsicContentSize()
        needsLayout = true
        superview?.needsLayout = true
        // Each comes in as a new message does: it rises and fades in.
        for view in [sent, reply] {
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: Self.rise * scale)
            Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
        }
    }

    func clearRetries() {
        for retry in retries { retry.views.forEach { $0.removeFromSuperview() } }
        retries = []
    }

    /// Chief's note as the message under its question (nil: none); the last bubble of the group takes the tail.
    func showNote(_ note: String?) {
        if let note { noteBubble.text = note }
        noteBubble.isHidden = note == nil
        askBubble.hasTail = note == nil
    }
}
