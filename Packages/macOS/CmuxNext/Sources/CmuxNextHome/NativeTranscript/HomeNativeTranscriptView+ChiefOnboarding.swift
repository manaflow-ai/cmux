public import AppKit

/// Transparent clipping container for Meet Chief under the transcript header:
/// clips the card as it scrolls upward with the conversation while letting clicks outside the card
/// pass directly through to the transcript underneath.
final class HomeChiefOnboardingClipView: NSView {
    private weak var card: HomeChiefOnboardingCard?
    private weak var scrollTarget: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    func attach(card: HomeChiefOnboardingCard, scrollTarget: NSView) {
        self.card = card
        self.scrollTarget = scrollTarget
        if card.superview !== self {
            addSubview(card)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let card, !card.isHidden else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local), card.frame.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        scrollTarget?.scrollWheel(with: event)
    }
}

/// Meet Chief (``HomeChiefOnboardingCard``) on the Chief chat: hosts Chief's zero-friction opening
/// message, transparent auto-pick statement, and optional Liquid Glass pill. Never hides transcript
/// rows and never vanishes when the person sends their first prompt.
extension HomeNativeTranscriptView {
    /// Shows Meet Chief at `state`, or removes it (nil).
    public func showChiefOnboarding(_ state: HomeChiefOnboardingState?) {
        let appearing = chiefOnboarding.state == nil && state != nil
        if let state {
            if appearing {
                chiefOnboardingScrollsWithRows = !(state.reopened && !transcript.isEmpty)
            }
            chiefOnboarding.apply(state)
        } else if chiefOnboarding.state != nil {
            chiefOnboarding.clear()
            onboardingTopClearance = 0
            updateRowsTopClearance()
        }
        let hidden = state == nil
        chiefOnboarding.isHidden = hidden
        chiefOnboardingClip.isHidden = hidden
        // Never hide transcript rows: messages sent by the user and Chief's replies render right below.
        transcript.rowsHidden = false
        updateFirstRun()
        needsLayout = true
        if appearing { chiefOnboarding.animateIn() }
    }

    /// Updates the visible queued-prompt preview while Chief's tiny startup probe finishes.
    public func setChiefOnboardingQueuedPrompt(_ prompt: String?) {
        chiefOnboarding.setQueuedPrompt(prompt)
        needsLayout = true
    }

    /// Auto-sends a prompt that was queued while the startup model check was in flight.
    public func submitQueuedChiefPrompt(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        transcript.setDraft(trimmed)
        _ = transcript.sendDraft()
    }

    /// Focuses the transcript's primary message composer.
    public func focusPrimaryInputForTyping() {
        transcript.focusPrimaryInputForTyping()
    }

    func chiefOnboardingClicked(_ action: HomeChiefOnboardingAction) {
        onChiefOnboarding(action)
        if action == .dismiss {
            transcript.focusPrimaryInputForTyping()
        }
    }

    /// Only captures a prompt while the tiny startup probe is still running so it can auto-send
    /// on the auto-picked harness the instant the probe resolves; once ready, returns false so
    /// prompts send straight to Chief.
    func chiefOnboardingAnswered(_ text: String) -> Bool {
        guard !chiefOnboarding.isHidden, chiefOnboarding.state != nil else { return false }
        return onChiefOnboardingQueuePrompt?(text) ?? false
    }

    /// Places Meet Chief at the top of the chat pane under the header and reserves `rowsTopClearance`
    /// so messages sent by the person appear cleanly beneath it and scroll together naturally.
    func layoutChiefOnboarding(in panel: CGRect) {
        guard !chiefOnboarding.isHidden else {
            if onboardingTopClearance != 0 {
                onboardingTopClearance = 0
                updateRowsTopClearance()
            }
            return
        }
        if chiefOnboardingClip.frame != panel {
            chiefOnboardingClip.frame = panel
        }
        let scale = chiefOnboarding.scale, tail = HomeChiefOnboardingCard.tailReach * scale
        let edge = 20 * scale
        let width = max(0, panel.width - 2 * edge + 2 * tail).rounded()
        let height = chiefOnboarding.height(for: width)
        let scrollOffset = chiefOnboardingScrollsWithRows ? transcript.scrolledFromTop : 0
        let topPad = 14 * scale
        let frame = CGRect(x: (edge - tail).rounded(), y: (topPad - scrollOffset).rounded(), width: width, height: height)
        if chiefOnboarding.frame != frame { chiefOnboarding.frame = frame }

        let nextClearance = chiefOnboardingScrollsWithRows ? ceil(topPad + height + 12 * scale) : 0
        if onboardingTopClearance != nextClearance {
            onboardingTopClearance = nextClearance
            updateRowsTopClearance()
        }
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Meet Chief is on screen (capture scenes settle on it).
    public var debugChiefOnboardingShown: Bool {
        !chiefOnboarding.isHiddenOrHasHiddenAncestor && chiefOnboarding.window != nil && chiefOnboarding.frame.height > 0
    }
    /// The state Meet Chief shows, nil for none.
    public var debugChiefOnboardingState: HomeChiefOnboardingState? { chiefOnboarding.state }
    #endif
}
