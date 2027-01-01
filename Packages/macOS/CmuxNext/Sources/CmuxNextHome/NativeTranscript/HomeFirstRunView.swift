import AppKit
import CmuxNextDesign
import CmuxNextHomeModel
import CmuxNextIcons

/// What a first-run row asks the app to do (`HomeNativeTranscriptView.onFirstRunAction`).
public enum HomeFirstRunAction: Sendable, Equatable {
    /// A new terminal tab (the sidebar's New Terminal Tab, `newSurface`).
    case openTerminal
    /// A new agent chat (`palette.newAgentChat`).
    case startAgent
    /// Import Workspaces from Classic cmux (`workspace.importClassic`): its preview, then its toast.
    case importClassic
}

/// The empty Chief conversation's first-run panel, the Chief's front page: the Chief's face
/// and what it does (`HomeFirstRunHero`), then things to do now, each a row with its shortcut
/// (start an agent, open a terminal), then the user's agents
/// at a glance, most urgent first, each opening its tab, then the "Switching" card with the
/// core switching keys (`HomeFirstRunSwitchCard`, hidden for good by its Hide button). Hidden
/// once the conversation has a message (`HomeNativeTranscriptView.updateFirstRun`). A short
/// pane drops agent rows first, then the hero.
final class HomeFirstRunView: NSView {
    let terminal = HomeFirstRunRow(title: HomeStrings.firstRunOpenTerminal, icon: .terminalNew)
    let agent = HomeFirstRunRow(title: HomeStrings.firstRunStartAgent, icon: .agentChat)
    /// Import Workspaces from Classic cmux: arranged only while classic left workspaces not yet here
    /// (`setOffersClassic`), so an upgrade never lands on an empty list without the way back to them.
    let classic = HomeFirstRunRow(title: HomeStrings.firstRunImportClassic, icon: .actionDownload)
    /// Classic left workspaces that are not here yet.
    private(set) var offersClassic = false
    /// The Chief's face and what it does; out of the layout when it does not fit.
    let hero = HomeFirstRunHero()
    /// The Chief's first-open message, above the hero (`setIntro`); out of the layout until it has text and fits.
    let intro = HomeFirstRunIntro()
    /// The intro's text, nil while no intro shows.
    private(set) var introText: String?
    private lazy var introHeight = intro.heightAnchor.constraint(equalToConstant: 0)
    private lazy var introWidth = intro.widthAnchor.constraint(equalToConstant: Self.maxWidth)
    let starters = HomeStarterChips()
    private lazy var startersHeight = starters.heightAnchor.constraint(equalToConstant: 0)
    private lazy var startersWidth = starters.widthAnchor.constraint(equalToConstant: Self.maxWidth)
    private lazy var heroHeight = hero.heightAnchor.constraint(equalToConstant: 0)
    private lazy var heroWidth = hero.widthAnchor.constraint(equalToConstant: Self.maxWidth)
    /// "Your agents", over the agent rows; out of the stack with no agents.
    let agentsHeader = ChromeLabel(labelWithString: HomeStrings.firstRunAgentsHeader)
    /// One row per listed agent (`setAgents`), the status word at the trailing edge.
    private(set) var agentRows: [HomeFirstRunRow] = []
    private(set) var agents: [HomeAgentGlance] = []
    /// The core switching keys; out of the layout while hidden.
    let switchCard = HomeFirstRunSwitchCard()
    private lazy var cardHeight = switchCard.heightAnchor.constraint(equalToConstant: 0)
    private lazy var cardWidth = switchCard.widthAnchor.constraint(equalToConstant: Self.maxWidth)
    private let stack = NSStackView()
    private var scale: CGFloat = 1
    private var colors: Colors?
    private lazy var headerWidth = agentsHeader.widthAnchor.constraint(equalToConstant: Self.maxWidth)
    /// Called when the user picks open a terminal or start an agent.
    var onAction: (HomeFirstRunAction) -> Void = { _ in }
    /// Called with an agent's tab id when the user picks its row.
    var onAgent: (String) -> Void = { _ in }

    static let maxWidth: CGFloat = 340

    /// How many times the panel measured its parts (the full pass of `layout()`). A pane width change that keeps the
    /// column's width, and any layout while the panel is hidden, add none (HomeFirstRunWidthChangeTests).
    private(set) var measurePasses = 0
    /// How many times the panel asked its stack for its fitting size (HomeFirstRunWidthChangeTests).
    private(set) var fittingSizePasses = 0

    /// What the last measure pass measured the parts from: the column's width, the scale and everything the panel
    /// shows. A layout with the same values keeps every part's size and only centres the column (a pane resize above
    /// `maxWidth` + 48 pt: one layout a frame in a key resize of the Home), and with a new height fits again (`fit`).
    /// Compared, so a part its owner changes directly (`starters`) is in it too; `setShortcuts` clears it, because the
    /// card's `apply` changes what shows with the same keys.
    private struct Measured: Equatable {
        var column, scale: CGFloat
        var intro: String?
        var offersClassic: Bool
        var prompts: [String]
        var startersLook: HomeStarterChips.Look
        var switching: HomeSwitchKeys?
        var agents: [HomeAgentGlance]
    }

    private var measured: Measured?

    /// What the last fit kept: the height it fitted, which parts showed (`Fit`), and the stack's fitting size then.
    private var fitted: (height: CGFloat, fit: Fit, size: CGSize)?

    /// Which parts fit: what the stack's fitting size depends on besides the measured parts' sizes.
    private struct Fit: Equatable {
        var actions, card, intro, hero, starters: Bool
        var agents: Int
    }

    /// A hidden panel (a conversation with messages) is not measured: it is when it shows again.
    override var isHidden: Bool {
        didSet { if oldValue, !isHidden { needsLayout = true } }
    }

    var rows: [HomeFirstRunRow] { actionRows + agentRows }
    /// The action rows, in panel order.
    var actionRows: [HomeFirstRunRow] { offersClassic ? [agent, terminal, classic] : [agent, terminal] }

    /// The theme's colours, kept for agent rows made after the last theme pass.
    private struct Colors {
        var primary, secondary, tertiary, fill, hover, border, attention, danger, done: NSColor
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        switchCard.isHidden = true
        switchCard.translatesAutoresizingMaskIntoConstraints = false
        cardHeight.isActive = true
        cardWidth.isActive = true
        starters.translatesAutoresizingMaskIntoConstraints = false
        startersHeight.isActive = true
        startersWidth.isActive = true
        hero.translatesAutoresizingMaskIntoConstraints = false
        heroHeight.isActive = true
        heroWidth.isActive = true
        intro.translatesAutoresizingMaskIntoConstraints = false
        intro.isHidden = true
        introHeight.isActive = true
        introWidth.isActive = true
        agentsHeader.font = .systemFont(ofSize: TypeScale.Base.detail, weight: TypeScale.emphasis)
        agentsHeader.isSelectable = false
        agentsHeader.lineBreakMode = .byTruncatingTail
        agentsHeader.setAccessibilityRole(.staticText)
        headerWidth.isActive = true
        terminal.onClick = { [weak self] in self?.onAction(.openTerminal) }
        agent.onClick = { [weak self] in self?.onAction(.startAgent) }
        classic.onClick = { [weak self] in self?.onAction(.importClassic) }
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        // The stack is sized by frame (`layout()`), and it is still at its zero frame when the
        // engine first solves the parts' fixed widths and heights: with required edges every new
        // Home logged three or more "Unable to simultaneously satisfy constraints" on the main
        // thread (hero, starters and Switching card against a 0 x 0 stack). Just below required
        // the zero-size pass clips instead; 999 still beats the fitting-size compression, so
        // `fittingSize` and the resting column are the same.
        stack.setClippingResistancePriority(.init(999), for: .horizontal)
        stack.setClippingResistancePriority(.init(999), for: .vertical)
        arrange()
        addSubview(stack)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The agents to list: at most five, most urgent first. No agents, no
    /// list. Rows are rebuilt only when what they show changed.
    func setAgents(_ list: [HomeAgentGlance]) {
        let shown = HomeAgentGlance.shortlist(list)
        guard shown != agents else { return }
        // A rebuild drops the old rows; keep keyboard focus on the same agent, or the column.
        let focused = zip(agents, agentRows).first { window?.firstResponder === $0.1 }?.0.id
        agents = shown
        agentRows = shown.map { glance in
            let row = HomeFirstRunRow(title: glance.title, icon: glance.icon)
            // The status word is the row's trailing text and VoiceOver's value, not a shortcut.
            let word = HomeStrings.firstRunAgentStatus(glance.status)
            row.shortcut = word
            row.activity.configure(glance.indicator, style: glance.indicatorStyle)
            row.setAccessibilityHelp(nil)
            row.setAccessibilityValue(word)
            row.applyScale(scale)
            let id = glance.id
            row.onClick = { [weak self] in self?.onAgent(id) }
            return row
        }
        arrange()
        applyStoredColors()
        needsLayout = true
        if let focused {
            FocusRoute(.system, "Home first run: agents listed").moveKeyboard(in: window, to: zip(shown, agentRows).first { $0.0.id == focused }?.1 ?? agent)
        }
    }

    /// The stack's views in order, with the gaps between groups.
    private func arrange() {
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        let listed: [NSView] = agentRows.isEmpty ? [] : [agentsHeader] + agentRows
        var views: [NSView] = introText == nil ? [] : [intro]
        views += [hero, starters] as [NSView]
        views += actionRows as [NSView]
        views += listed
        views.append(switchCard)
        for view in views { stack.addArrangedSubview(view) }
        applySpacing()
    }

    /// Shows only what fits above the field, so the panel never runs under
    /// the compose field (a long draft grows it up into the panel): agent
    /// rows go first, least urgent first (the heading with the last one),
    /// then the hero, then the Switching card, then the action rows together.
    /// Measured from the parts' fixed heights, and a view's `isHidden`
    /// changes only when what fits does (hidden arranged views leave the
    /// stack's layout).
    @discardableResult
    private func fitAgentRows() -> Fit {
        let row = HomeFirstRunRow.height * scale, gap = 6 * scale, group = 14 * scale
        let actions = CGFloat(actionRows.count) * row + CGFloat(actionRows.count - 1) * gap
        let actionsFit = actions <= bounds.height
        if stack.isHidden != !actionsFit { stack.isHidden = !actionsFit }
        // The card's keys are set (Hide clears them); it shows when it fits under the rows.
        let cardPart = group + cardHeight.constant
        let wantsCard = !switchCard.lineViews.isEmpty
        let cardFits = wantsCard && actionsFit && actions + cardPart <= bounds.height
        if switchCard.isHidden != !cardFits { switchCard.isHidden = !cardFits }
        let card = cardFits ? cardPart : 0
        // The hero goes before the card or any action row does: it shows only when it fits with
        // them, and only while a card that has keys still shows (a tall card can outsize it).
        // The Chief's intro is the first thing on a first open: it goes above the hero and shows only
        // when it fits with the card and the action rows; the hero, the starters and the agent rows make room for it.
        let introPart = introText == nil ? 0 : introHeight.constant + Self.heroGap * scale
        let introFits = introText != nil && actionsFit && actions + card + introPart <= bounds.height
        if intro.isHidden != !introFits { intro.isHidden = !introFits }
        let introSpace = introFits ? introPart : 0
        let heroPart = heroHeight.constant + Self.heroGap * scale
        let heroFits = actionsFit && cardFits == wantsCard && actions + card + introSpace + heroPart <= bounds.height
        if hero.isHidden != !heroFits { hero.isHidden = !heroFits }
        let starterPart = starters.prompts.isEmpty ? 0 : startersHeight.constant + group
        let startersFit = !starters.prompts.isEmpty && actionsFit
            && actions + card + introSpace + (heroFits ? heroPart : 0) + starterPart <= bounds.height
        if starters.isHidden != !startersFit { starters.isHidden = !startersFit }
        let base = actions + card + introSpace + (heroFits ? heroPart : 0) + (startersFit ? starterPart : 0)
        let header = group + ceil(agentsHeader.intrinsicContentSize.height)
        // Agent rows go first: none while the intro, the hero or the card it wants has gone.
        var shown = heroFits && cardFits == wantsCard && introFits == (introText != nil) ? agentRows.count : 0
        while shown > 0, base + header + CGFloat(shown) * (gap + row) > bounds.height { shown -= 1 }
        for (index, view) in agentRows.enumerated() where view.isHidden != (index >= shown) { view.isHidden = index >= shown }
        if agentsHeader.isHidden != (shown == 0) { agentsHeader.isHidden = shown == 0 }
        // The group gap follows the last listed row; set only on change.
        for (index, view) in agentRows.enumerated() {
            let spacing = index == shown - 1 ? group : NSStackView.useDefaultSpacing
            if stack.customSpacing(after: view) != spacing { stack.setCustomSpacing(spacing, after: view) }
        }
        return Fit(actions: actionsFit, card: cardFits, intro: introFits, hero: heroFits, starters: startersFit, agents: shown)
    }

    private func applySpacing() {
        stack.spacing = 6 * scale
        // The group gap follows the last action row; a row before it keeps the row gap.
        stack.setCustomSpacing(offersClassic ? NSStackView.useDefaultSpacing : 14 * scale, after: terminal)
        if offersClassic { stack.setCustomSpacing(14 * scale, after: classic) }
        stack.setCustomSpacing(14 * scale, after: starters)
        stack.setCustomSpacing(Self.heroGap * scale, after: hero)
        // Only while the intro is arranged: NSStackView throws for a view that is not in it.
        if stack.arrangedSubviews.contains(intro) { stack.setCustomSpacing(Self.heroGap * scale, after: intro) }
    }

    /// The space between the hero and the first row.
    static let heroGap: CGFloat = 20

    /// Shows the Chief's first-open message above the hero, or removes it (nil). The bubble rises in
    /// the first time it gets text; the same text again changes nothing.
    func setIntro(_ text: String?) {
        guard text != introText else { return }
        let appearing = introText == nil && text != nil
        introText = text
        if let text { intro.setText(text) }
        arrange()
        applyStoredColors()
        needsLayout = true
        if appearing { intro.animateIn() }
    }

    /// Shows or removes the Import Workspaces from Classic cmux row; the same answer again changes nothing.
    func setOffersClassic(_ offers: Bool) {
        guard offers != offersClassic else { return }
        offersClassic = offers
        arrange()
        applyStoredColors()
        needsLayout = true
    }

    /// Applies the live interface scale to this native empty state.
    func applyScale(_ scale: CGFloat) {
        guard self.scale != scale else { return }
        self.scale = scale
        switchCard.applyScale(scale)
        hero.applyScale(scale)
        intro.applyScale(scale)
        starters.applyScale(scale)
        agentsHeader.font = .systemFont(ofSize: TypeScale.Base.detail * scale, weight: TypeScale.emphasis)
        applySpacing()
        for row in rows + (offersClassic ? [] : [classic]) { row.applyScale(scale) }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    /// The rows' shortcuts and the Switching card's keys, as the live
    /// binding table has them (cmux.json and keybindings.json included); nil
    /// hides a row's shortcut, nil `switching` hides the card.
    func setShortcuts(terminal: String?, agent: String?, switching: HomeSwitchKeys?) {
        self.terminal.shortcut = terminal
        self.agent.shortcut = agent
        switchCard.apply(switching)
        measured = nil // `apply` shows a card with keys again, also with the same keys: the fit pass decides
        needsLayout = true
    }

    /// Colours from the theme (caller runs inside `performWithTheme`): text
    /// tiers, the rows' raised fill, hover fill and hairline, and the status
    /// words' colours (needs you, failed, done; the rest stay quiet).
    func applyColors(primary: NSColor, secondary: NSColor, tertiary: NSColor, fill: NSColor, hover: NSColor, border: NSColor,
                     attention: NSColor, danger: NSColor, done: NSColor) { // theme-scoped
        colors = Colors(primary: primary, secondary: secondary, tertiary: tertiary, fill: fill, hover: hover, border: border,
                        attention: attention, danger: danger, done: done)
        applyStoredColors()
    }

    private func applyStoredColors() {
        guard let colors else { return }
        switchCard.applyColors(primary: colors.primary, tertiary: colors.tertiary, fill: colors.fill, border: colors.border)
        agentsHeader.textColor = colors.tertiary
        hero.applyColors(primary: colors.primary, secondary: colors.secondary)
        intro.applyColors(text: colors.primary, fill: colors.fill)
        starters.applyColors(text: colors.primary, fill: colors.fill)
        for row in actionRows {
            row.applyColors(text: colors.primary, quiet: colors.tertiary, fill: colors.fill, hover: colors.hover, border: colors.border)
        }
        for (row, glance) in zip(agentRows, agents) {
            let word: NSColor = switch glance.status {
            case .needsYou: colors.attention
            case .failed: colors.danger
            case .done: colors.done
            case .idle, .working: colors.tertiary
            }
            row.applyColors(text: colors.primary, quiet: word, fill: colors.fill, hover: colors.hover, border: colors.border)
        }
    }

    override func layout() { // perf-hot: 1ms motion-frame (each frame of a key resize of the Home)
        super.layout()
        guard !isHidden else { return }
        let width = max(0, min(Self.maxWidth * scale, bounds.width - 48 * scale))
        let inputs = Measured(column: width, scale: scale, intro: introText, offersClassic: offersClassic,
                              prompts: starters.prompts, startersLook: starters.look, switching: switchCard.keys, agents: agents)
        if inputs == measured {
            // Nothing the parts are measured from changed (a pane width change around a column that keeps its
            // own, or a layout request with no change): the column moves, no part is measured.
            if fitted?.height != bounds.height {
                // A new height (a window drag up or down, each live-resize step): what fits may change, no part's size.
                place(width: width, measuredAgain: false)
                return
            }
            let x = (bounds.width - width) / 2
            if stack.frame.minX != x { stack.setFrameOrigin(CGPoint(x: x, y: stack.frame.minY)) }
            return
        }
        measured = inputs
        measurePasses += 1
        for row in rows { row.width = width }
        if headerWidth.constant != width { headerWidth.constant = width }
        if cardWidth.constant != width { cardWidth.constant = width }
        if heroWidth.constant != width { heroWidth.constant = width }
        if introWidth.constant != width { introWidth.constant = width }
        if startersWidth.constant != width { startersWidth.constant = width }
        let starterTall = starters.measure(width: width)
        if startersHeight.constant != starterTall { startersHeight.constant = starterTall }
        let heroTall = hero.height(for: width)
        if heroHeight.constant != heroTall { heroHeight.constant = heroTall }
        let introTall = intro.height(for: width)
        if introHeight.constant != introTall { introHeight.constant = introTall }
        let card = switchCard.height(for: width)
        if cardHeight.constant != card { cardHeight.constant = card }
        place(width: width, measuredAgain: true)
    }

    /// Fits the parts to the height and places the stack: its fitting size is asked again only after a measure or when
    /// which parts fit changed.
    private func place(width: CGFloat, measuredAgain: Bool) {
        let fit = fitAgentRows()
        let size: CGSize
        if !measuredAgain, let fitted, fitted.fit == fit {
            size = fitted.size
        } else {
            fittingSizePasses += 1
            size = stack.fittingSize
        }
        fitted = (bounds.height, fit, size)
        stack.frame = CGRect(x: (bounds.width - width) / 2, y: max(0, (bounds.height - size.height) / 2),
                             width: width, height: size.height)
    }
}
