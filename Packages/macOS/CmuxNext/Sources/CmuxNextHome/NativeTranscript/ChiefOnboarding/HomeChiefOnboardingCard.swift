import AppKit
import CmuxNextDesign
import CmuxNextHomeModel
import CmuxNextIcons
import CmuxNextSettings

/// Meet Chief on the empty Chief chat (``ChiefOnboarding``), drawn as Chief's first message (the lab's inline
/// variant, outputs/2026-12-07-chief-onboarding): the step's sentence in Chief's received bubble, a rich attachment
/// card under it with the step's content, then a row of pills: the primary (Continue, Start chatting on the last
/// step), Back, and Skip as quiet text.
///
/// The steps go from simple to more, as the lab's: what Chief does (agents, memory, follow-ups); the harness and
/// model its turns run on (the harness cards, the model menu, the effort and subagent routing); then its name, photo
/// and permissions. It draws a value (``HomeChiefOnboardingState``) and reports clicks (`onAction`); it holds no model.
final class HomeChiefOnboardingCard: NSView, NSTextFieldDelegate {
    /// The current step's message, and under it Chief's question (the last bubble of the group, with the tail).
    let bubble = HomeChiefOnboardingBubble()
    let askBubble = HomeChiefOnboardingBubble()
    /// Chief's reply to a typed answer it could not use, or the engine's note: a message under the question, above the
    /// card (Lucas 2026-12-08: "comments like this should be sent as a message"). It takes the group's tail.
    let noteBubble = HomeChiefOnboardingBubble()
    /// The steps answered so far (``rebuildHistory(for:)``).
    var history: [Exchange] = []
    /// What the person typed as each step's answer (``takeAnswer(_:)``).
    var replies: [ChiefOnboardingStep: String] = [:]
    /// This step's typed answers it could not use, each with Chief's reply (``takeAnswer(_:)``): one more pair for
    /// every such message (Lucas 2026-12-08).
    var retries: [Retry] = []
    /// The attachment card under the bubble.
    let surface = NSView()
    let primary = HomeChiefOnboardingButton(style: .primary, title: HomeChiefOnboardingStrings.next)
    let back = HomeChiefOnboardingButton(style: .secondary, title: HomeChiefOnboardingStrings.back)
    let skip = HomeChiefOnboardingButton(style: .quiet, title: HomeChiefOnboardingStrings.skip)
    // The harness step.
    let modelLabel = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.model)
    let modelPopup = HomeChiefOnboardingPopup()
    let effortLabel = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.effort)
    let effortSegments = HomeChiefOnboardingSegments()
    let autoRouteLabel = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.autoRoute)
    let autoRouteDetail = ChromeLabel(wrappingLabelWithString: HomeChiefOnboardingStrings.autoRouteDetail)
    let autoRouteSwitch = HomeChiefOnboardingSwitch()
    /// The picked harness's install and sign-in, in the model rows' place while it is not signed in (A Tiles).
    let setupView = HomeChiefOnboardingSetupView()
    // The customize step.
    let avatar = HomeChiefOnboardingAvatar()
    let nameField = NSTextField()
    let nameFieldBox = NSView()
    var cachedPlaceholderKey: (text: String, font: NSFont, color: NSColor)?
    let permissionsLabel = ChromeLabel(labelWithString: HomeChiefOnboardingStrings.permissions)
    let modeSegments = HomeChiefOnboardingSegments()
    /// The picked mode's line, that an administrator sets it, or that the last change did not save.
    let modeHint = ChromeLabel(wrappingLabelWithString: "")
    /// The card's hairlines between its rows and sections (placed by layout, as many as it needs).
    var separators: [NSView] = []
    /// The meet step's rows.
    private(set) var features: [HomeChiefOnboardingFeatureRow] = []
    /// The harness step's cards.
    private(set) var tiles: [HomeChiefOnboardingHarnessTile] = []
    private(set) var state: HomeChiefOnboardingState?
    var onAction: (HomeChiefOnboardingAction) -> Void = { _ in }
    /// The live interface scale (``applyScale(_:)``).
    private(set) var scale: CGFloat = 1
    var colors: Colors?

    /// The harness step's views other than its cards.
    var harnessViews: [NSView] {
        [modelLabel, modelPopup, effortLabel, effortSegments, autoRouteLabel, autoRouteDetail, autoRouteSwitch, setupView]
    }
    /// The customize step's views.
    var customizeViews: [NSView] { [avatar, nameFieldBox, nameField, permissionsLabel, modeSegments, modeHint] }

    /// Chief's bubbles' and the card's widest (the lab's `max-width: 432px`).
    static let maxWidth: CGFloat = 432
    /// How far a new step's content rises into place.
    static let rise: CGFloat = 6

    override init(frame: NSRect) {
        super.init(frame: frame)
        bubble.hasTail = false
        addSubview(bubble)
        addSubview(askBubble)
        noteBubble.isHidden = true
        addSubview(noteBubble)
        surface.wantsLayer = true
        addSubview(surface)
        for label in [modelLabel, effortLabel, autoRouteLabel, autoRouteDetail, permissionsLabel, modeHint] {
            label.isSelectable = false
            label.setAccessibilityRole(.staticText)
        }
        for label in [autoRouteDetail, modeHint] { label.maximumNumberOfLines = 0 }
        nameFieldBox.wantsLayer = true
        nameField.isBordered = false
        nameField.isBezeled = false
        nameField.drawsBackground = false
        nameField.focusRingType = .none
        nameField.usesSingleLineMode = true
        nameField.lineBreakMode = .byTruncatingTail
        nameField.cell?.isScrollable = true
        nameField.delegate = self
        nameField.setAccessibilityLabel(HomeChiefOnboardingStrings.name)
        for view in harnessViews + customizeViews { addSubview(view) }
        // Each control is named by its row's label, so VoiceOver reads more than "switch, off".
        for (control, name) in [(modelPopup, HomeChiefOnboardingStrings.model), (effortSegments, HomeChiefOnboardingStrings.effort),
                                (autoRouteSwitch, HomeChiefOnboardingStrings.autoRoute), (modeSegments, HomeChiefOnboardingStrings.permissions)] as [(NSView, String)] {
            control.setAccessibilityLabel(name)
        }
        modelPopup.onPick = { [weak self] value in self?.onAction(.model(value)) }
        effortSegments.onPick = { [weak self] value in self?.onAction(.effort(value)) }
        autoRouteSwitch.onToggle = { [weak self] on in self?.onAction(.autoRoute(on)) }
        setupView.onAction = { [weak self] action in self?.onAction(action) }
        avatar.onClick = { [weak self] in self?.onAction(.editPhoto) }
        modeSegments.setItems(ChiefPermissionMode.allCases.map { (value: $0.rawValue, title: Self.modeName($0)) })
        modeSegments.onPick = { [weak self] value in
            guard let mode = ChiefPermissionMode(rawValue: value) else { return }
            self?.onAction(.choose(mode))
        }
        for button in [primary, back, skip] { addSubview(button) }
        skip.onClick = { [weak self] in self?.onAction(.skip) }
        back.onClick = { [weak self] in self?.onAction(.back) }
        primary.onClick = { [weak self] in
            self?.commitName()
            self?.onAction(.next)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(HomeChiefOnboardingStrings.title(.meet))
        applyFonts()
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `state`. A new step rebuilds the content and plays its short entrance; the same step only updates
    /// what changed (a pick, a failed save, the engine's answer).
    func apply(_ state: HomeChiefOnboardingState) {
        guard state != self.state else { return }
        let newStep = state.step != self.state?.step
        let oldHarnesses = self.state?.engine?.harnesses.map(\.id)
        let historyBefore = history.count
        self.state = state
        if newStep { clearRetries() }
        rebuildHistory(for: state)
        // The step's title and count have no line of their own in the chat: VoiceOver reads them on the group.
        setAccessibilityValue(HomeChiefOnboardingStrings.progress(state.index + 1, of: state.count))
        // No offered harness signed in on this Mac: Chief says it installs one and the person signs in.
        let noneReady = state.step == .harness && state.engine.map { engine in
            !engine.setups.isEmpty && !engine.harnesses.contains { engine.setups[$0.id]?.state == .ready }
        } == true
        bubble.text = noneReady ? HomeChiefOnboardingStrings.harnessNoneReady : HomeChiefOnboardingStrings.message(state.step)
        askBubble.text = HomeChiefOnboardingStrings.ask(state.step)
        primary.title = state.isLast ? HomeChiefOnboardingStrings.start : HomeChiefOnboardingStrings.next
        back.isHidden = !state.canGoBack
        let harness = state.step == .harness, customize = state.step == .customize
        if newStep || oldHarnesses != state.engine?.harnesses.map(\.id) { rebuildContent(for: state) }
        applyHarness(state, shown: harness)
        applyCustomize(state, shown: customize)
        applyStoredColors()
        invalidateIntrinsicContentSize()
        needsLayout = true
        superview?.needsLayout = true
        if newStep { animateContentIn(newAnswer: history.count > historyBefore ? history.last?.answer : nil) }
    }

    private func applyHarness(_ state: HomeChiefOnboardingState, shown: Bool) {
        let engine = state.engine
        for view in harnessViews { view.isHidden = !shown }
        showNote(shown ? engine?.note : nil)
        let busy = engine?.busy ?? true
        for tile in tiles {
            tile.isOn = tile.id == engine?.harness
            tile.isEnabled = !busy
            tile.showSetup(Self.tileState(tile.id, engine), line: engine?.setups[tile.id].map(HomeChiefOnboardingStrings.setupLine)
                ?? HomeChiefOnboardingStrings.harnessDetail(tile.id))
        }
        // The picked harness not signed in: its setup rows in the model rows' place, and Continue waits.
        let picked = engine?.harness
        let setup = picked.flatMap { engine?.setups[$0] }
        let needsSetup = shown && setup.map { $0.state != .ready } == true
        if let picked, let setup, needsSetup {
            let title = engine?.harnesses.first { $0.id == picked }?.title ?? picked
            setupView.show(harness: picked, title: title, setup: setup, way: engine?.way(for: picked), activity: engine?.activity)
        }
        setupView.isHidden = !needsSetup
        primary.isEnabled = !shown || engine?.isReady(picked) != false
        let models = engine?.models ?? []
        modelPopup.show(items: models, selected: engine?.model, title: engine?.modelTitle ?? "")
        modelPopup.isEnabled = !busy
        for view in [modelLabel, modelPopup] as [NSView] { view.isHidden = !shown || needsSetup || models.count < 2 }
        let efforts = engine?.efforts ?? []
        effortSegments.setItems(efforts.compactMap { item in item.value.map { (value: $0, title: item.title) } })
        effortSegments.selected = engine?.effort
        effortSegments.isEnabled = !busy
        for view in [effortLabel, effortSegments] as [NSView] { view.isHidden = !shown || needsSetup || efforts.isEmpty }
        for view in [autoRouteLabel, autoRouteDetail, autoRouteSwitch] as [NSView] { view.isHidden = !shown || needsSetup }
        autoRouteSwitch.isOn = state.autoRoute
    }

    /// A harness card's state at its trailing edge: its install or sign-in while one runs, Ready, or Set up for a
    /// harness not signed in (installed or not: Lucas 2026-12-09, no "Get", grey not yellow); nil while acpmux has not said.
    static func tileState(_ id: String, _ engine: HomeChiefOnboardingEngine?) -> HomeChiefOnboardingHarnessTile.SetupState? {
        guard let engine, let setup = engine.setups[id] else { return nil }
        switch engine.activity {
        case .installing(let harness) where harness == id: return .installing
        case .signingIn(let harness, _) where harness == id, .enteringCode(let harness, _) where harness == id: return .signingIn
        default: return setup.state == .ready ? .ready : .setUp
        }
    }

    private func applyCustomize(_ state: HomeChiefOnboardingState, shown: Bool) {
        for view in customizeViews { view.isHidden = !shown }
        avatar.show(name: state.chiefName)
        if nameField.currentEditor() == nil { nameField.stringValue = state.chiefName }
        modeSegments.selected = state.mode.rawValue
        modeSegments.isEnabled = state.canChooseMode
        modeHint.stringValue = state.writeFailed || state.renameFailed ? HomeChiefOnboardingStrings.writeFailed
            : state.modeManaged ? HomeChiefOnboardingStrings.managed : HomeChiefOnboardingStrings.modeDetail(state.mode)
    }

    /// Forgets what it showed (the card left); the next ``apply(_:)`` builds its step again.
    func clear() {
        state = nil
        replies = [:]
        clearRetries()
        showNote(nil)
        for exchange in history { exchange.views.forEach { $0.removeFromSuperview() } }
        history = []
    }

    private func rebuildContent(for state: HomeChiefOnboardingState) {
        for view in features as [NSView] + tiles as [NSView] { view.removeFromSuperview() }
        features = []
        tiles = []
        switch state.step {
        case .meet:
            features = [
                HomeChiefOnboardingFeatureRow(icon: .agentChat, title: HomeChiefOnboardingStrings.agentsTitle,
                                              detail: HomeChiefOnboardingStrings.agentsDetail),
                HomeChiefOnboardingFeatureRow(icon: .toolThought, title: HomeChiefOnboardingStrings.memoryTitle,
                                              detail: HomeChiefOnboardingStrings.memoryDetail),
                HomeChiefOnboardingFeatureRow(icon: .notification, title: HomeChiefOnboardingStrings.followUpTitle,
                                              detail: HomeChiefOnboardingStrings.followUpDetail),
            ]
        case .harness:
            let harnesses = state.engine?.harnesses ?? HomeChiefOnboardingEngine.offered
            tiles = harnesses.map { harness in
                let tag = harness.isDefault ? HomeChiefOnboardingStrings.defaultTag : nil
                let tile = HomeChiefOnboardingHarnessTile(id: harness.id, title: harness.title,
                                                          detail: HomeChiefOnboardingStrings.harnessDetail(harness.id), tag: tag)
                tile.onClick = { [weak self] in self?.onAction(.harness(harness.id)) }
                return tile
            }
        case .customize:
            break
        }
        for row in features { row.applyScale(scale); addSubview(row) }
        for tile in tiles { tile.applyScale(scale); addSubview(tile) }
        setAccessibilityLabel(HomeChiefOnboardingStrings.title(state.step))
    }

    /// The mode's name as Settings shows it (`chief.permissionMode`'s choices), so the card and Settings agree.
    static func modeName(_ mode: ChiefPermissionMode) -> String {
        guard let descriptor = SettingsSchema.descriptor(for: ["chief", "permissionMode"]), case .choice(let choices) = descriptor.kind,
              let choice = choices.first(where: { $0.value == mode.rawValue }) else { return mode.rawValue }
        return choice.title
    }

    // MARK: Name

    /// Sends the typed name once it differs from the Chief's.
    private func commitName() {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let state, state.step == .customize, !name.isEmpty, name != state.chiefName else { return }
        onAction(.rename(name))
    }

    func controlTextDidEndEditing(_ obj: Notification) { commitName() }

    func controlTextDidChange(_ obj: Notification) { avatar.show(name: nameField.stringValue) }

    // MARK: Motion

    /// The step's message, card and pills rise and fade in, as a new message does (the lab's 6 point rise), on
    /// the Home motion gate (Reduce Motion: a fade only; animation off: in place).
    private func animateContentIn(newAnswer: NSView?) {
        var views: [NSView] = [bubble, askBubble, noteBubble, surface, primary, back, skip]
        if let newAnswer { views.insert(newAnswer, at: 0) }
        views += harnessViews + customizeViews
        views += separators
        views += features as [NSView]
        views += tiles as [NSView]
        for view in views {
            guard !view.isHidden else { continue }
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: Self.rise * scale)
            Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
        }
    }

    /// The card's entrance the first time it shows: it rises and fades in (as the Chief's intro bubble does).
    func animateIn() {
        wantsLayer = true
        guard let layer else { return }
        Motion.home.set(layer, "transform.translation.y", to: CGFloat(0), movementFade: .fadeIn, from: 2 * Self.rise * scale)
        Motion.home.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
    }

    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        for view in [bubble, askBubble, noteBubble] + history.flatMap(\.views) + retries.flatMap(\.views) { view.applyScale(scale) }
        for button in [skip, back, primary] { button.applyScale(scale) }
        for row in features { row.applyScale(scale) }
        for tile in tiles { tile.applyScale(scale) }
        modelPopup.applyScale(scale)
        effortSegments.applyScale(scale)
        setupView.applyScale(scale)
        modeSegments.applyScale(scale)
        autoRouteSwitch.applyScale(scale)
        avatar.applyScale(scale)
        applyFonts()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func applyFonts() {
        surface.layer?.cornerRadius = Self.cardRadius * scale // concentric-allow: a chat bubble's corner; its capsule buttons sit in rows, not on its edge
        nameFieldBox.layer?.cornerRadius = Self.fieldRadius * scale
        // The lab's setting labels (12.5 medium) and lines (11) on the type scale's steps.
        for label in [modelLabel, effortLabel, autoRouteLabel, permissionsLabel] {
            label.font = .systemFont(ofSize: TypeScale.Base.body * scale)
        }
        for label in [autoRouteDetail, modeHint] { label.font = .systemFont(ofSize: TypeScale.Base.caption * scale) }
        nameField.font = .systemFont(ofSize: TypeScale.Base.body * scale)
    }

    /// The card's height when `width` wide.
    func height(for width: CGFloat) -> CGFloat { frames(width: width).height }

    override func layout() {
        super.layout()
        let frames = frames(width: bounds.width)
        syncSeparators(frames.lines)
        for (view, frame) in frames.place where view.frame != frame {
            view.frame = frame
            if let bubble = view as? HomeChiefOnboardingBubble, bubble.outgoing { bubble.updateGradientPoints() }
        }
    }

    /// Refreshes outgoing bubbles' viewport-anchored gradient after the card shifts vertically in the pane.
    func updateBubbleGradients() {
        for view in history.map(\.answer) + retries.map(\.sent) { view.updateGradientPoints() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyStoredColors()
        needsLayout = true
    }
}
