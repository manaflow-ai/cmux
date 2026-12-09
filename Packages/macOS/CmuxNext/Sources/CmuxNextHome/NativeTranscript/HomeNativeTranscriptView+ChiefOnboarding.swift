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

/// Meet Chief (``HomeChiefOnboardingCard``) & unified floating Chief model picker
/// (``HomeChiefModelPickerPanel``) on the Chief chat:
/// - Inline Meet Chief pill expands smoothly downward right below the pill with 0 px upward jump
///   while user messages below glide down/up in lockstep.
/// - Top `Chief >` header pill opens the exact same 3-column Liquid Glass model picker in a
///   floating `NSPanel` anchored cleanly beneath `Chief >`.
/// - Never hides transcript rows and never vanishes when the person sends their first prompt.
extension HomeNativeTranscriptView {
    /// True while the floating `Chief >` Liquid Glass model picker panel is on screen.
    public var isChiefModelPickerShown: Bool { chiefModelPickerPanel?.isShown ?? false }

    /// Shows Meet Chief at `state`, or hides it (nil).
    public func showChiefOnboarding(_ state: HomeChiefOnboardingState?) {
        let appearing = chiefOnboarding.isHidden && state != nil
        if let state {
            if appearing {
                chiefOnboardingScrollsWithRows = !(state.reopened && !transcript.isEmpty)
            }
            chiefOnboarding.apply(state)
        } else if !chiefOnboarding.isHidden {
            chiefOnboarding.clear()
            onboardingTopClearance = 0
            transcript.setRowsTopClearance(pinnedTopClearance, keepTopAnchored: false)
        }
        let hidden = state == nil
        chiefOnboarding.isHidden = hidden
        chiefOnboardingClip.isHidden = hidden
        // Stack short conversations cleanly from the top directly underneath Meet Chief (no empty
        // black void pushing the user's first "hi" to the bottom edge). Standard bottom-anchored
        // scrolling seamlessly takes over once messages fill the viewport.
        transcript.topAlignShortTranscript = !hidden && chiefOnboardingScrollsWithRows
        // Never hide transcript rows: messages sent by the user and Chief's replies render right below.
        transcript.rowsHidden = false
        updateFirstRun()
        needsLayout = true
        if appearing { chiefOnboarding.animateIn() }
    }

    /// Updates the shared model picker state (used by the top `Chief >` floating picker even when
    /// Meet Chief onboarding is not shown).
    public func updateChiefModelPickerState(_ state: HomeChiefOnboardingState) {
        chiefOnboarding.apply(state)
    }

    /// Toggles the unified floating Liquid Glass 3-column model picker anchored beneath the top
    /// `Chief >` header pill. Returns true if shown.
    @discardableResult
    public func toggleChiefModelPicker(openOnly: Bool = false) -> Bool {
        if let panel = chiefModelPickerPanel, panel.isShown {
            if !openOnly { panel.close(returnFocus: false) }
            return openOnly
        }
        if chiefOnboarding.isInlineDrawerVisible {
            chiefOnboarding.closeInlinePicker(animated: false, returnFocus: false)
        }
        let panel = chiefModelPickerPanel ?? makeChiefModelPickerPanel()
        return panel.show(relativeTo: namePill, toggles: namePillToggles)
    }

    /// Closes both the floating `Chief >` model picker and the inline Meet Chief model picker drawer.
    public func closeChiefModelPicker(returnFocus: Bool = false) {
        if let panel = chiefModelPickerPanel, panel.isShown {
            panel.close(returnFocus: returnFocus)
        }
        if chiefOnboarding.isInlineDrawerVisible {
            chiefOnboarding.closeInlinePicker(animated: true, returnFocus: returnFocus)
        }
    }

    private func makeChiefModelPickerPanel() -> HomeChiefModelPickerPanel {
        let panel = HomeChiefModelPickerPanel(model: chiefOnboarding.model)
        panel.onClose = { [weak self] returnFocus in
            if returnFocus {
                self?.transcript.focusPrimaryInputForTyping()
            }
        }
        chiefModelPickerPanel = panel
        return panel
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

    /// Re-runs Meet Chief layout immediately on each frame of the 120Hz inline drawer spring so
    /// the card and top-stacked transcript messages below glide in pixel-exact lockstep.
    func layoutChiefOnboardingNow() {
        guard !chiefOnboarding.isHidden else { return }
        let top = transcript.headerHeight + pinnedSectionClearance
        let panel = CGRect(x: 0, y: top, width: bounds.width, height: max(0, transcript.fieldTop - top))
        layoutChiefOnboarding(in: panel)
    }

    /// Places Meet Chief pinned strictly at the top of the chat pane under the header and updates
    /// `rowsTopClearance` in lockstep (with `keepTopAnchored: true`) so expanding the inline
    /// dropdown glides top-stacked user messages downward while Chief's intro & pill stay 100% stationary.
    func layoutChiefOnboarding(in panel: CGRect) {
        guard !chiefOnboarding.isHidden else {
            if onboardingTopClearance != 0 {
                onboardingTopClearance = 0
                transcript.topAlignShortTranscript = false
                transcript.setRowsTopClearance(pinnedTopClearance, keepTopAnchored: false)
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
        let topPad = 14 * scale

        let nextClearance = chiefOnboardingScrollsWithRows ? ceil(topPad + height + 12 * scale) : 0
        if onboardingTopClearance != nextClearance {
            onboardingTopClearance = nextClearance
            transcript.setRowsTopClearance(pinnedTopClearance + onboardingTopClearance, keepTopAnchored: true)
        }

        // Pin Chief strictly at `topPad` while empty or top-anchored so expanding the inline drawer
        // NEVER pushes Chief's intro bubble upward under the `Chief >` header.
        let scrollOffset: CGFloat = (chiefOnboardingScrollsWithRows && !transcript.isEmpty)
            ? transcript.scrolledFromTop
            : 0
        let frame = CGRect(x: (edge - tail).rounded(), y: (topPad - scrollOffset).rounded(), width: width, height: height)
        if chiefOnboarding.frame != frame { chiefOnboarding.frame = frame }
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
