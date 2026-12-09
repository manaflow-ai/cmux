import AppKit
import CmuxNextDesign
import CmuxNextHomeModel

/// Meet Chief on the empty Chief chat (``ChiefOnboarding``): one calm conversation, no wizard. Chief greets the
/// person and says what it does, a tiny spinner reads which coding agents this Mac has signed in, then Chief says
/// what it runs on by default. Under that, one Liquid Glass pill (``HomeChiefModelPill``) opens the model picker
/// (``HomeChiefModelPicker``), and "Things to try asking me" offers four prompts that go straight to Chief.
///
/// Nothing blocks the message box: a message sent while the check runs waits here (``showHeld(_:)``) and goes as
/// soon as it ends. It draws a value (``HomeChiefOnboardingState``) and reports clicks (`onAction`); it holds no model.
final class HomeChiefOnboardingCard: NSView {
    let greeting = HomeChiefOnboardingBubble()
    let capabilities = HomeChiefOnboardingBubble()
    /// "By default, I’m running on …", once the check ends.
    let detected = HomeChiefOnboardingBubble()
    let spinner = StatusIndicatorView.spinner()
    let checking = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.checking)
    let changeLabel = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.changeModel)
    let pill = HomeChiefModelPill()
    /// On a Mac with none of Claude, Antigravity or Codex signed in: Particle-1 first (one glass capsule), then the
    /// person's own agents, each with the button it needs (Install or Sign in).
    let particle = HomeChiefParticleOption()
    let offers = HomeChiefAgentOffers(harnesses: [ChiefBackend.claude.id, HomeChiefOnboardingEngine.antigravity, ChiefBackend.codex.id])
    let tryLabel = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.tryAsking)
    let starters: [HomeChiefOnboardingButton] = HomeChiefOnboardingStrings.starters.map {
        HomeChiefOnboardingButton(style: .secondary, title: $0)
    }
    /// A message the person sent while the check ran, shown as sent until it goes.
    let held = HomeChiefOnboardingBubble(outgoing: true)
    let devBar: HomeChiefOnboardingDevBar? = HomeChiefOnboardingDevBar.isAvailable ? HomeChiefOnboardingDevBar() : nil
    private(set) var state: HomeChiefOnboardingState?
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    /// The live interface scale (``applyScale(_:)``).
    private(set) var scale: CGFloat = 1
    var colors: Colors?
    /// The DEV stage: the system's appearance, or Light or Dark on a page of their own.
    private(set) var stage = HomeChiefOnboardingDevBar.Stage.system
    private var keyMonitor: Any?
    /// The pill's click: the transcript opens Chief's one model picker under the top "Chief >" pill.
    var onPill: () -> Void = {}
    /// DEV: a picker design picked (the bar, or Control-Option-1 to 4 while the card shows).
    var onVariant: (ChiefPickerVariant) -> Void = { _ in }
    /// DEV: the stage changed (the open picker follows its appearance).
    var onStage: (NSAppearance?) -> Void = { _ in }

    /// Chief's bubbles' widest (the lab's `max-width: 432px`), plus the tail's room before them.
    static let maxWidth: CGFloat = 432 + HomeChiefOnboardingBubble.tailReach
    /// How far new content rises into place.
    static let rise: CGFloat = 6

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        greeting.text = HomeChiefOnboardingStrings.greeting
        capabilities.text = HomeChiefOnboardingStrings.capabilities
        greeting.hasTail = false
        detected.isHidden = true
        held.isHidden = true
        for bubble in [greeting, capabilities, detected, held] { addSubview(bubble) }
        // The line beside it says what runs; VoiceOver reads that, not the spinner.
        spinner.setAccessibilityElement(false)
        for label in [checking, changeLabel, tryLabel] {
            label.isSelectable = false
            label.setAccessibilityRole(.staticText)
        }
        for view in [spinner, checking, changeLabel, pill, tryLabel, particle, offers] as [NSView] { addSubview(view) }
        particle.isHidden = true
        offers.isHidden = true
        // Start free: Chief runs on Particle-1 (it already does after the check), and the keys go to the message box.
        particle.onClick = { [weak self] in
            self?.onAction(.harness(HomeChiefOnboardingEngine.particle))
            self?.onEscape()
        }
        offers.onConnect = { [weak self] harness, installed in self?.onAction(installed ? .signIn(harness) : .install(harness)) }
        for (button, prompt) in zip(starters, HomeChiefOnboardingStrings.starters) {
            button.onClick = { [weak self] in self?.onAction(.starter(prompt)) }
            addSubview(button)
        }
        pill.onClick = { [weak self] in self?.onPill() }
        if let devBar {
            devBar.onVariant = { [weak self] variant in self?.onVariant(variant) }
            devBar.onSimulate = { [weak self] simulation in self?.onAction(.simulate(simulation)) }
            devBar.onStage = { [weak self] stage in self?.pickStage(stage) }
            addSubview(devBar)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(HomeChiefOnboardingStrings.title)
        applyFonts()
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Whether the startup check is still reading (or nothing was read yet).
    var isChecking: Bool { state?.engine.map { $0.detection == .checking } ?? true }

    /// Shows `state`; what the check found rises in once it ends.
    func apply(_ state: HomeChiefOnboardingState) {
        guard state != self.state else { return }
        let wasChecking = isChecking
        self.state = state
        let engine = state.engine
        let checkingNow = isChecking
        spinner.spin(checkingNow)
        checking.isHidden = !checkingNow // the spinner shows and hides itself with spin(_:)
        for view in [detected, changeLabel, pill] as [NSView] { view.isHidden = checkingNow }
        capabilities.hasTail = checkingNow
        detected.text = Self.detectedLine(engine?.detected)
        pill.show(engine: engine, mode: ChiefPermissionModeName(title: HomeChiefOnboardingStrings.mode(state.mode)))
        showCleanMac(checkingNow ? nil : engine)
        devBar?.show(variant: ChiefPickerVariant.stored, simulation: engine?.simulation ?? .live)
        applyStoredColors()
        invalidateIntrinsicContentSize()
        needsLayout = true
        superview?.needsLayout = true
        if wasChecking, !checkingNow { riseIn([detected, changeLabel, pill, particle, offers]) }
    }

    /// Chief's "By default" line for what the check found.
    static func detectedLine(_ detected: HomeChiefOnboardingEngine.Detected?) -> String {
        guard let detected else { return "" }
        if detected.noneSignedIn { return HomeChiefOnboardingStrings.noneSignedIn }
        let account = [detected.authSource, detected.endpoint].compactMap { $0 }.filter { !$0.isEmpty }
        return HomeChiefOnboardingStrings.detected(model: detected.modelTitle, harness: HomeChiefOnboardingStrings.product(detected.harness),
                                                   account: account.isEmpty ? nil : account.joined(separator: " · "))
    }

    /// The clean Mac block, shown when none of Claude, Antigravity or Codex is signed in.
    private func showCleanMac(_ engine: HomeChiefOnboardingEngine?) {
        let clean = engine?.detected?.noneSignedIn == true
        particle.isHidden = !clean
        offers.isHidden = !clean
        offers.show { engine?.account($0)?.installed == true }
    }

    /// Forgets what it showed (the card left); the next ``apply(_:)`` builds it again.
    func clear() {
        state = nil
        showHeld(nil)
    }

    /// Shows `text` as the person's message waiting for the check (nil: none).
    func showHeld(_ text: String?) {
        held.text = text ?? ""
        let appearing = held.isHidden && text != nil
        held.isHidden = text == nil
        applyStoredColors()
        invalidateIntrinsicContentSize()
        needsLayout = true
        superview?.needsLayout = true
        if appearing { riseIn([held]) }
    }

    // MARK: DEV

    /// Shows `variant` as the DEV bar's pick.
    func showVariant(_ variant: ChiefPickerVariant) {
        devBar?.show(variant: variant, simulation: state?.engine?.simulation ?? .live)
    }

    private func pickStage(_ stage: HomeChiefOnboardingDevBar.Stage) {
        self.stage = stage
        appearance = stage.appearance
        onStage(stage.appearance)
        applyStoredColors()
        needsLayout = true
        superview?.needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeKeyMonitor()
        } else if devBar != nil, keyMonitor == nil {
            // DEV: Control-Option-1 to 4 switch the picker design from anywhere in this window.
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, event.window === window, !isHiddenOrHasHiddenAncestor, state != nil,
                      event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.control, .option],
                      let digit = event.charactersIgnoringModifiers.flatMap(Int.init), let variant = ChiefPickerVariant(rawValue: digit) else {
                    return event
                }
                onVariant(variant)
                return nil
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    // MARK: Keys

    /// The card's controls in reading order: the pill, the sign-ins, then the prompts (Tab follows the same order).
    private var keyStops: [NSView] {
        ([pill, particle] as [NSView] + offers.buttons + starters).filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    /// Up and Down move between the pill, the sign-ins and the prompts (the buttons pass on the keys they do not
    /// use); Escape gives the keys back to the message box.
    override func keyDown(with event: NSEvent) {
        let stops = keyStops
        guard let window, let current = stops.firstIndex(where: { $0 === window.firstResponder }) else { return super.keyDown(with: event) }
        switch event.keyCode {
        case 125: FocusRoute(.person, "Meet Chief: Down to the next control").moveKeyboard(in: window, to: stops[min(stops.count - 1, current + 1)])
        case 126: FocusRoute(.person, "Meet Chief: Up to the previous control").moveKeyboard(in: window, to: stops[max(0, current - 1)])
        case 53: onEscape() // Escape
        default: super.keyDown(with: event)
        }
    }

    /// Escape on the card: the transcript puts the keys back in the message box.
    var onEscape: () -> Void = {}

    // MARK: Motion

    /// `views` rise and fade in, as a new message does (the lab's 6 point rise), on the Home motion gate (Reduce
    /// Motion: a fade only; animation off: in place).
    private func riseIn(_ views: [NSView]) {
        for view in views where !view.isHidden {
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: Self.rise * scale)
            Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
        }
    }

    /// The card's entrance the first time it shows: it rises and fades in (as the Chief's intro bubble does).
    func animateIn() {
        guard let layer else { return }
        Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: 2 * Self.rise * scale)
        Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        for bubble in [greeting, capabilities, detected, held] { bubble.applyScale(scale) }
        for button in starters { button.applyScale(scale) }
        pill.applyScale(scale)
        particle.applyScale(scale)
        offers.applyScale(scale)
        applyFonts()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func applyFonts() {
        checking.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        for label in [changeLabel, tryLabel] { label.font = .systemFont(ofSize: TypeScale.Base.detail * scale, weight: TypeScale.emphasis) }
    }

    /// The card's height when `width` wide.
    func height(for width: CGFloat) -> CGFloat { frames(width: width).height }

    override func layout() {
        super.layout()
        for (view, frame) in frames(width: bounds.width).place where view.frame != frame { view.frame = frame }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyStoredColors()
        needsLayout = true
    }
}
