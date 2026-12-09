import AppKit
import CmuxNextDesign
import CmuxNextHomeModel

/// Meet Chief on the empty Chief chat (``ChiefOnboarding``), as a conversation and nothing else: no card, no steps,
/// no button that must be pressed. Chief's messages are its own received bubbles: who it is, what it does, and what
/// it runs on. While the startup check reads the connected models, a small spinner stands where that last message
/// will be. Then one glass pill (``HomeChiefModelPill``) shows every engine choice (harness, model, effort,
/// permission mode); a click opens the Chief's model picker under the header's name pill (its own panel, so
/// nothing here moves; HomeChiefOnboardingCard+Picker.swift), and four prompts under it send themselves into the chat. The message box stays live the whole time: a message typed during the check shows as sent and goes
/// when the check answers.
///
/// On a Mac with nothing connected, Chief says so and offers two ways on in the pill's place: start on Particle-1
/// at once (``HomeChiefOnboardingParticleOption``, the one glass surface), or connect Claude Code, Antigravity or
/// Codex, each row with exactly what it needs, Install or Sign in (``HomeChiefOnboardingOfferList``). In a dev build a bar at the top switches the picker layout, previews the
/// startup states and fixes a light or dark stage (``HomeChiefOnboardingDevBar``).
///
/// It draws a value (``HomeChiefOnboardingState``) and reports clicks (`onAction`); it holds no model.
final class HomeChiefOnboardingCard: NSView {
    /// What the view shows under Chief's first two messages.
    enum Shape: Equatable {
        /// The startup check runs.
        case checking
        /// A harness runs the turns: the engine line, the pill and the prompts.
        case ready
        /// Nothing can run a turn: the offers.
        case clean
    }

    let helloBubble = HomeChiefOnboardingBubble()
    let aboutBubble = HomeChiefOnboardingBubble()
    /// What Chief runs on, or on a clean Mac what it found.
    let engineBubble = HomeChiefOnboardingBubble()
    /// "You can change the model here:", the last of Chief's group, over the pill.
    let changeBubble = HomeChiefOnboardingBubble()
    /// The message the person sent during the check, shown as sent until it goes.
    let heldBubble = HomeChiefOnboardingBubble(outgoing: true)
    let spinner = NSProgressIndicator()
    let checkingLabel = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.checking)
    let pill = HomeChiefModelPill()
    let tryLabel = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.tryAsking)
    let starters: [HomeChiefOnboardingButton]
    /// A Mac with nothing connected: start on Particle-1, over the person's own agents.
    let particleOption = HomeChiefOnboardingParticleOption()
    let offerList: HomeChiefOnboardingOfferList
    /// The DEV bar; nil outside a dev build.
    let dev: HomeChiefOnboardingDevBar?
    /// The page a fixed light or dark stage draws on.
    let stageFill = NSView()
    /// The chat's model picker, what it shows (the host's last ``showPicker(_:)``; nil: this chat has none) and the
    /// header's name pill it opens under (HomeChiefOnboardingCard+Picker.swift). It works after Meet Chief ended too.
    let picker = HomeChiefPickerController()
    var pickerState: HomeChiefOnboardingState?
    weak var pickerAnchor: NSView?
    /// A message Meet Chief held is going out now: Meet Chief does not take it again.
    var sendsHeld = false
    /// Whether the chat's window had the keys at its last report (``windowStateChanged(key:)``).
    private var windowIsKey = false
    private(set) var state: HomeChiefOnboardingState?
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    /// The keyboard leaves Meet Chief's controls (Tab past the last one, Shift-Tab before the first, or Esc): the
    /// host gives it back to the message box.
    var onLeaveKeyboard: () -> Void = {}
    /// The live interface scale (``applyScale(_:)``).
    private(set) var scale: CGFloat = 1
    var colors: Colors?
    /// The appearance it draws in (the DEV bar's stage).
    private(set) var stage = HomeChiefOnboardingStage.system

    /// Chief's bubbles' widest (the lab's `max-width: 432px`).
    static let column: CGFloat = 432
    /// How far new content rises into place.
    static let rise: CGFloat = 6

    var shape: Shape {
        guard let state, state.setup.phase != .checking else { return .checking }
        return state.needsConnection ? .clean : .ready
    }

    /// Chief's bubbles, in order.
    var bubbles: [HomeChiefOnboardingBubble] { [helloBubble, aboutBubble, engineBubble, changeBubble] }

    override init(frame: NSRect) {
        starters = HomeChiefOnboardingStrings.starters.map { HomeChiefOnboardingButton(style: .secondary, title: $0) }
        // The person's own agents, in the order the startup check prefers them; Particle-1 has its own option.
        offerList = HomeChiefOnboardingOfferList(harnesses: HomeChiefOnboardingEngine.offered.map(\.id)
            .filter { $0 != HomeChiefOnboardingEngine.particle })
        dev = HomeChiefOnboardingDev.isEnabled ? HomeChiefOnboardingDevBar() : nil
        super.init(frame: frame)
        wirePicker()
        stageFill.wantsLayer = true
        stageFill.layer?.cornerCurve = .continuous
        stageFill.isHidden = true
        addSubview(stageFill)
        helloBubble.text = HomeChiefOnboardingStrings.hello
        aboutBubble.text = HomeChiefOnboardingStrings.about
        changeBubble.text = HomeChiefOnboardingStrings.changeHere
        helloBubble.hasTail = false
        aboutBubble.hasTail = false
        for bubble in bubbles { addSubview(bubble) }
        addSubview(heldBubble)
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)
        for label in [checkingLabel, tryLabel] {
            label.isSelectable = false
            label.setAccessibilityRole(.staticText)
            addSubview(label)
        }
        pill.onClick = { [weak self] in self?.togglePicker() }
        addSubview(pill)
        for (button, text) in zip(starters, HomeChiefOnboardingStrings.starters) {
            button.onClick = { [weak self] in self?.onAction(.send(text)) }
            addSubview(button)
        }
        particleOption.onClick = { [weak self] in self?.onAction(.engine(harness: HomeChiefOnboardingEngine.particle, model: nil)) }
        addSubview(particleOption)
        offerList.onConnect = { [weak self] harness in self?.onAction(.connect(harness)) }
        addSubview(offerList)
        if let dev {
            dev.onStyle = { [weak self] style in self?.choose(style) }
            dev.onSimulate = { [weak self] simulation in self?.onAction(.simulate(simulation)) }
            dev.onStage = { [weak self] stage in self?.choose(stage) }
            dev.show(style: .current, stage: stage, simulated: false)
            addSubview(dev)
        }
        // The keyboard's order through the controls: each hands the arrows, Tab and Esc to the card.
        for control in [pill, particleOption] as [HomeChiefGlassControl] {
            control.onKey = { [weak self, weak control] event in
                guard let self, let control else { return false }
                return takeKey(event, on: control)
            }
        }
        for button in starters + offerList.rows.map(\.button) {
            button.onKey = { [weak self, weak button] event in
                guard let self, let button else { return false }
                return takeKey(event, on: button)
            }
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(HomeChiefOnboardingStrings.title)
        applyFonts()
        showShape()
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `state`. The check's answer brings in what follows it (Chief's engine line, the pill, the prompts, or
    /// the offers) under the messages already there, so nothing above moves.
    func apply(_ state: HomeChiefOnboardingState) {
        guard state != self.state else { return }
        let before = self.state == nil ? nil : shape
        self.state = state
        engineBubble.text = state.engineLine ?? ""
        pill.show(harness: state.harness, model: state.modelName, detail: HomeChiefPickerContext(state).detailLine)
        heldBubble.text = state.held ?? ""
        offerList.show(state.setup)
        dev?.show(style: .current, stage: stage, simulated: state.setup.simulated)
        showShape()
        applyStoredColors()
        invalidateIntrinsicContentSize()
        needsLayout = true
        superview?.needsLayout = true
        if let before, before != shape, shape != .checking { animateAnswerIn() }
    }

    /// Hides and shows the views of the shape on screen.
    private func showShape() {
        let shape = shape
        let checking = shape == .checking, ready = shape == .ready, clean = shape == .clean
        spinner.isHidden = !checking
        checkingLabel.isHidden = !checking
        if checking { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        engineBubble.isHidden = checking
        // The tail is on the last bubble of Chief's group.
        engineBubble.hasTail = clean
        changeBubble.isHidden = !ready
        pill.isHidden = !ready
        tryLabel.isHidden = !ready
        for button in starters { button.isHidden = !ready }
        particleOption.isHidden = !clean
        offerList.isHidden = !clean
        heldBubble.isHidden = state?.held == nil
    }

    /// Forgets what it showed (the view left); the next ``apply(_:)`` starts again.
    func clear() {
        state = nil
        showShape()
    }

    // MARK: The picker and the DEV bar

    /// The ink the model picker draws in: the chat's own, or the DEV bar's fixed stage while Meet Chief shows; nil
    /// before the chat's colours arrived.
    var pickerInk: HomeChiefOnboardingInk? { isHidden ? colors?.ink : colors.map(look)?.ink }
    /// The DEV bar fixed the look (Light or Dark) while Meet Chief shows: the picker paints its own card in it.
    var pickerIsSolid: Bool { !isHidden && stage != .system }

    /// The DEV bar picked a layout: the picker opens in it, so two layouts compare in two clicks.
    private func choose(_ style: HomeChiefPickerStyle) {
        HomeChiefPickerStyle.current = style
        dev?.show(style: style, stage: stage, simulated: state?.setup.simulated ?? false)
        if window != nil { openPicker(in: style) }
    }

    private func choose(_ stage: HomeChiefOnboardingStage) {
        guard stage != self.stage else { return }
        self.stage = stage
        dev?.show(style: .current, stage: stage, simulated: state?.setup.simulated ?? false)
        applyStoredColors()
        refreshPicker()
        needsLayout = true
        superview?.needsLayout = true
    }

    /// Control-Option-1 to 4 pick a layout (dev builds), while Meet Chief shows or the picker is open; true when
    /// the key was one of them.
    func takeStyleKey(_ event: NSEvent) -> Bool {
        guard dev != nil, picker.isOpen || (state != nil && !isHiddenOrHasHiddenAncestor),
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock]) == [.control, .option],
              let style = Self.styleKeys[event.keyCode] else { return false }
        choose(style)
        return true
    }

    /// The key codes of 1, 2, 3 and 4.
    private static let styleKeys: [UInt16: HomeChiefPickerStyle] = [18: .concentric, 19: .menu, 20: .split, 21: .lens]

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        takeStyleKey(event) || super.performKeyEquivalent(with: event)
    }

    // MARK: The keyboard

    /// The controls the keyboard goes through, top to bottom, in the shape on screen: the pill and the prompts, or
    /// on a Mac with nothing connected the Particle-1 option and each agent's button.
    private var keyChain: [NSView] {
        switch shape {
        case .checking: []
        case .ready: [pill] + (starters as [NSView])
        case .clean: [particleOption] + (offerList.rows.map(\.button) as [NSView])
        }
    }

    /// Takes the keyboard from the message box (Tab there): the first control, or the last one for Shift-Tab.
    /// False with nothing to take it (Meet Chief does not show, or the check still runs).
    func takeKeyboard(backward: Bool) -> Bool {
        guard state != nil, !isHiddenOrHasHiddenAncestor, let window, let target = backward ? keyChain.last : keyChain.first else { return false }
        return FocusRoute(.person, "Meet Chief: Tab from the message box").moveKeyboard(in: window, to: target)
    }

    /// A key on one of the controls: Tab, Down and Right go to the next one, Shift-Tab, Up and Left to the one
    /// before, and past either end, or on Esc, the keyboard goes back to the message box. (Down on the pill opens
    /// the picker, as on any pop-up button, and never comes here.)
    private func takeKey(_ event: NSEvent, on control: NSView) -> Bool {
        let chain = keyChain
        guard let at = chain.firstIndex(where: { $0 === control }) else { return false }
        let delta: Int
        switch event.keyCode {
        case 48: delta = event.modifierFlags.contains(.shift) ? -1 : 1 // Tab
        case 125, 124: delta = 1 // Down, Right
        case 126, 123: delta = -1 // Up, Left
        case 53: // Esc
            onLeaveKeyboard()
            return true
        default: return false
        }
        let next = at + delta
        if next >= 0, let target = chain.dropFirst(next).first {
            _ = FocusRoute(.person, "Meet Chief: a key moved to the next control").moveKeyboard(in: window, to: target)
        } else {
            onLeaveKeyboard()
        }
        return true
    }

    /// A message sent from the box while Meet Chief shows: Meet Chief takes it (true, and the box clears), keeps
    /// Chief's greeting in the chat, and sends it on (the host's `sendChiefOnboardingHeld`). False sends it as usual:
    /// no Meet Chief on screen, or the message is the one it sends on.
    func takeSend(_ text: String) -> Bool {
        guard !sendsHeld, !isHidden, state != nil else { return false }
        onAction(.send(text))
        return true
    }

    // MARK: Coming back to cmux

    /// The model picker belongs to the window the chat leaves.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow !== window { picker.close() }
    }

    /// The chat's window turned key or gave the keys up (the chat's own window observer tells it, so Meet Chief adds
    /// none). The person back in cmux, perhaps from a sign-in: on a Mac with nothing connected the check runs again.
    func windowStateChanged(key: Bool) {
        defer { windowIsKey = key }
        guard key, !windowIsKey, let state, state.needsConnection, !state.setup.simulated, !isHiddenOrHasHiddenAncestor else { return }
        onAction(.recheck)
    }

    // MARK: Motion

    /// What the check's answer brought rises and fades in, as a new message does, on the Home motion gate (Reduce
    /// Motion: a fade only; animation off: in place).
    private func animateAnswerIn() {
        let views: [NSView] = [engineBubble, changeBubble, pill, tryLabel, particleOption, offerList] + (starters as [NSView])
        for view in views where !view.isHidden {
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: Self.rise * scale)
            Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
        }
    }

    /// The entrance the first time it shows: it rises and fades in (as the Chief's intro bubble does).
    func animateIn() {
        wantsLayer = true
        guard let layer else { return }
        Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: 2 * Self.rise * scale)
        Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        for bubble in bubbles + [heldBubble] { bubble.applyScale(scale) }
        pill.applyScale(scale)
        for button in starters { button.applyScale(scale) }
        particleOption.applyScale(scale)
        offerList.applyScale(scale)
        dev?.applyScale(scale)
        applyFonts()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func applyFonts() {
        checkingLabel.font = .systemFont(ofSize: TypeScale.Base.detail * scale)
        tryLabel.font = .systemFont(ofSize: TypeScale.Base.caption * scale, weight: TypeScale.emphasis)
    }

    override func layout() {
        super.layout()
        let frames = frames(width: bounds.width)
        for (view, frame) in frames.place where view.frame != frame { view.frame = frame }
        stageFill.frame = bounds
        stageFill.layer?.cornerRadius = 14 * scale // radius-allow: the DEV stage's page, a surface of its own
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyStoredColors()
        needsLayout = true
    }
}
