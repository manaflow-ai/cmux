public import AppKit
import CmuxNextDesign
import CmuxNextHome

/// The Chief's profile (Lawrence's reference, 2026-11-04, after Grok's bot panel): the avatar and name
/// centered, the tabs Details · Settings · Computer, then the tab.
///
/// Two places show it. The Chief's settings popover (``HomeChiefSettingsPopover``), which the Messages
/// page's name pill opens, carries the Chief's whole settings card (``settings``): Details and Settings
/// are its sections and Computer adds the Computer Use picker of a Chief of this Mac, so every setting
/// is in exactly one tab. The expanded computer page (a tab beside Home, ``isExpanded``) has no card and
/// a close button at the top right: Details says where the Chief runs and links to Settings, and
/// Computer shows the screen large.
///
/// Computer always shows, so the feature can be found: without a plan that pays for cmux Cloud it is
/// the upsell, for a Chief of this Mac it offers the move or a Cloud machine, and while the Chief has
/// none (never set up, or the one it had is gone) it offers one or says how to ask. Under a live screen the control bar says who drives and changes it.
@MainActor
public final class HomeChiefProfileView: NSView {
    /// Why the Computer tab has no screen; nil when it does.
    public enum Gate: String, Codable, Equatable, Sendable {
        case paywall, needsCloudChief, notSetUp
        /// A Chief of this Mac that uses one of the person's Cloud machines (its desktop opens on its own).
        case machine
        /// A Chief of this Mac with no computer of its own yet: Set Up Computer gives it one, as a Cloud Chief's
        /// (the move to the Cloud and the Computer Use picker stay).
        case noComputer
        /// The app could not read the plan and the Cloud service has not said either: the tab says why and reads it
        /// again on its own, rather than an upsell or a Set Up the server may refuse (cmux issue 59902).
        case planUnreadable
    }

    /// The gate for a read: the plan first, since the upsell is the same wherever the Chief runs. A Chief of this
    /// Mac uses the Cloud machine picked for it, else its own computer once it has one (`hasComputer`), else
    /// `setsUp` offers one (``localComputer``). Rust's `chief_settings.profileGate`.
    /// `planUnreadable`: the plan read failed and nothing else says the plan allows it; a computer on screen still shows.
    public nonisolated static func gate(paid: Bool, cloudChief: Bool, hasComputer: Bool, machine: Bool = false, setsUp: Bool = false,
                                        planUnreadable: Bool = false) -> Gate? {
        HomeChiefCardRules.profileGate(paid: paid, cloudChief: cloudChief, hasComputer: hasComputer, machine: machine, setsUp: setsUp,
                                       planUnreadable: planUnreadable)
    }

    /// Why a Set Up Computer ask made no computer, when asking again as it is would not help.
    public enum SetUpRefusal: Error, Equatable, Sendable {
        /// The owner's Chiefs on their Mac hold as many computers as they may at once (`computer.local_limit`).
        case localLimit
        /// This server makes no computers (the route is not there, or it is not set up for them).
        case unavailable
    }

    static let columnWidth: CGFloat = 288
    static let popoverHorizontalInset: CGFloat = 14
    static let popoverBodyTop: CGFloat = 6
    static let popoverBodyBottom: CGFloat = 10
    /// The expanded page's note wraps at this width, however wide the screen it stands in for.
    static let expandedNoteWidth: CGFloat = 640
    /// The expanded page's height that is not the screen: the header (avatar, name, tabs), the
    /// control bar and the gaps, so the 16:10 screen fits the pane below it.
    static let expandedChrome: CGFloat = avatarTop + avatarSize + nameGap + 2 * tabsGap + 140
    static let avatarSize: CGFloat = 60
    static let avatarTop: CGFloat = 64
    /// The expanded page's ✕: its side, its inset from the page's right edge and its center under the top.
    static let closeSide: CGFloat = 32
    static let closeInset: CGFloat = 12
    static let closeCenterY: CGFloat = 26
    static let nameGap: CGFloat = 12
    static let tabsGap: CGFloat = 20

    public let computer = HomeChiefComputerSection()
    /// The Chief's settings card (the popover); nil on the expanded page.
    public let settings: HomeChiefSettingsView?
    /// The page shows the computer large (a tab beside Home, no card), not the popover.
    public var isExpanded: Bool { settings == nil }
    /// The Chief's name, read when the page opens and at each status read.
    public var name: () -> String = { "" } { didSet { refresh() } }
    /// Whether the plan pays for cmux Cloud.
    public var paid: () -> Bool = { false } { didSet { refresh() } }
    /// Whether the Chief runs in the Cloud.
    public var cloudChief: () -> Bool = { false } { didSet { refresh() } }
    /// Where the Chief runs, for Details on the expanded page.
    public var place: () -> String = { "" } { didSet { refresh() } }
    /// The expanded page's ✕.
    public var onClose: () -> Void = {}
    /// The tab on show changed: a pick, or the popover opened or closed (the chat's computer popup follows it).
    public var onTab: () -> Void = {}
    /// What the profile shows grew or shrank (a tab, the gate, the control bar, the card): the popover follows it.
    public var onResize: () -> Void = {}
    /// Whether its host shows it: the popover sets it, since a closed popover keeps its window (ordered out).
    /// The page leaves it true; there the window and hidden state alone say whether it is on screen.
    public var hostShows = true {
        didSet { if hostShows != oldValue { followVisibility() } }
    }
    /// Upgrade, on the paywall.
    public var onUpgrade: () -> Void = {}
    /// Why the plan could not be read (the app's last plan read failed and none is known); nil when it was read.
    public var planError: () -> String? = { nil } { didSet { refresh() } }
    /// Reads the plan again: ``planRetry``'s attempt while the plan could not be read.
    public var onRetryPlan: () -> Void = {}
    /// Reads the plan again on its own while the Computer tab says it could not be read (``followPlanRead(_:)``).
    let planRetry = AutoRetry(owner: "chief.computer.planRead")
    /// Move to Cloud, for a Chief of this Mac.
    public var onMoveToCloud: () -> Void = {}
    /// Set Up Computer, for a Cloud Chief with none: asks the Cloud service to make it one (made in the
    /// background; the status says when it is there). Nil: the note asks the Chief to turn one on instead.
    public var onProvision: (@MainActor () async throws -> Void)? { didSet { refresh() } }
    /// A Chief of this Mac's own computer target (engine.json's `computer`, `chief:<id>`): Set Up Computer's
    /// ``onProvision`` gives the Chief its own computer under this id, and the card then picks it for Computer Use, so
    /// its `cloud_computer` tool drives it. Nil: no Set Up Computer for a Chief of this Mac.
    public var localComputer: () -> String? = { nil } { didSet { refresh() } }
    /// Set Up Computer for a Chief of this Mac: makes a normal Cloud machine and answers its id; the card then
    /// picks it for Computer Use (engine.json's `machine:<id>`), as a pick in the picker does.
    public var makeMachine: (@MainActor () async throws -> String)? { didSet { refresh() } }
    /// Whether the Cloud machine the card picked is gone (deleted, or not on the team the app now reads): the tab then
    /// offers Set Up Computer again instead of waiting on a machine that will never answer.
    public var machineGone: (String) -> Bool = { _ in false } { didSet { refresh() } }
    /// The Set Up Computer ask in flight, or the reason the last one failed.
    var provisionAsk: ProvisionAsk = .idle
    enum ProvisionAsk: String, Codable, Equatable { case idle, asking, failed, localLimit, unavailable }
    /// All Chief Settings…, in the expanded page's Details.
    public var onSettings: () -> Void = {}
    /// Expand, on the screen: opens the expanded page (the popover only).
    public var onExpand: (() -> Void)? {
        didSet { computer.onExpand = onExpand }
    }
    /// Who drives the Chief's computer, and the person's input to it (``HomeChiefComputerControlBar``).
    public var control: HomeChiefComputerControlSource? {
        didSet { controlBar.source = control }
    }

    let tabs: HomeChiefSettingsTabs
    let avatar: HomeChiefAvatarButton
    let nameLabel = ThemedLabel(labelWithString: "")
    /// The expanded page's Details (the popover has Controls | Computer).
    let details = NSStackView()
    let placeLabel = ThemedLabel(labelWithString: "")
    let computerPane = NSStackView()
    /// The note and button that stand in for the screen.
    let gateBox = NSView()
    let gateIconBox = NSView()
    let gateLabel = ThemedLabel(wrappingLabelWithString: "")
    /// The computer glyph over the note.
    let gateGlyph = NSImageView()
    let gateButton = HomeChiefActionButton(title: "", primary: true, height: 28)
    /// Move to Cloud beside Set Up Computer, for a Chief of this Mac with no computer.
    let gateMoveButton = HomeChiefActionButton(title: HomeEngineStrings.computerMove, primary: false, height: 28)
    let controlBar = HomeChiefComputerControlBar()
    let scroll = NSScrollView()
    let column = NSStackView()
    /// Pinned V3 popover chrome (nil on the expanded page).
    var popoverHeader: NSView?
    var popoverHeaderDivider: NSView?
    var popoverTabsWrap: NSView?
    var popoverFooter: NSView?
    private(set) lazy var closeButton = HomeChiefCardCloseButton(label: HomeEngineStrings.closeCard, target: self, action: #selector(closeTab),
                                                                     size: Self.closeSide)
    /// What the tab shows now.
    private(set) var shownGate: Gate?
    /// The person's inputs, sent one after another.
    let inputs = HomeChiefComputerInputQueue()
    /// The popover or page is on screen: the computer and the card's sections read.
    private(set) var isOpen = false
    struct ControlKey: Equatable {
        let agent: String?
        let machine: String?
    }
    enum ShapeKey: Equatable {
        case popover(settingsHidden: Bool)
        case expanded(tab: HomeChiefProfileTab, gate: Gate?, controlHidden: Bool)
    }
    /// The computer the control bar changes now (``follow(agent:machine:make:)``).
    private(set) var controlKey: ControlKey?
    /// What the last refresh showed that sizes the profile (``onResize``).
    private(set) var shownShape: ShapeKey?

    public init(settings: HomeChiefSettingsView? = nil) {
        self.settings = settings
        tabs = HomeChiefSettingsTabs(segmented: settings != nil)
        avatar = settings?.avatarButton ?? HomeChiefAvatarButton(size: Self.avatarSize)
        super.init(frame: .zero)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(settings == nil ? "cmux.home.chief.profile" : "cmux.home.chief.profile.panel")
        buildColumn()
        tabs.shown = settings == nil ? [.details, .computer] : [.settings]
        tabs.select(settings == nil ? .computer : .settings)
        tabs.onPick = { [weak self] _ in
            self?.refresh()
            self?.onTab()
            self?.onResize()
        }
        computer.onResize = { [weak self] in
            self?.refresh()
            self?.onResize()
        }
        computer.onStatus = { [weak self] in self?.refresh() }
        planRetry.setAttempt { [weak self] in self?.readPlanAgain() }
        controlBar.chief = { [weak self] in self?.name() ?? "" }
        controlBar.onChange = { [weak self] in self?.followControl() }
        controlBar.beforeGiveBack = { [weak self] in
            let inFlight = self?.inputs.drop()
            await inFlight?.value
        }
        inputs.failed = { [weak self] in
            guard let self, controlBar.personDrives else { return }
            controlBar.sendFailed()
        }
        settings?.onResize = { [weak self] in
            self?.syncSettingsVisibility()
            self?.needsLayout = true
            self?.onResize()
        }
        settings?.onComputerShown = { [weak self] in self?.refresh() }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    nonisolated public override var isFlipped: Bool { true }

    /// The expanded page's widest column for the 16:10 screen to fit under the header (nil in the popover).
    var heightFit: NSLayoutConstraint?

    static func expandedWidth(height: CGFloat) -> CGFloat { max(0, (height - expandedChrome) * 16 / 10) }

    public override func layout() {
        if let heightFit {
            let width = Self.expandedWidth(height: bounds.height)
            if heightFit.constant != width { heightFit.constant = width }
        }
        super.layout()
    }

    /// The tab on show.
    public var selectedTab: HomeChiefProfileTab { tabs.selected }

    /// Shows `tab` (a gesture elsewhere asked for it: the computer popup asks for Computer).
    /// The Computer screen is removed from the Chief settings popover, so popover calls always show Controls.
    public func select(_ tab: HomeChiefProfileTab) {
        let target: HomeChiefProfileTab = settings != nil ? .settings : tab
        guard tabs.shown.contains(target) else { return }
        tabs.select(target)
        refresh()
    }

    /// The profile's height for its width (the popover's size).
    public func fittingHeight() -> CGFloat {
        layoutSubtreeIfNeeded()
        if let header = popoverHeader, let footer = popoverFooter {
            let dividerHeight = popoverHeaderDivider?.fittingSize.height ?? 0
            return header.fittingSize.height
                + dividerHeight
                + Self.popoverBodyTop + column.fittingSize.height + Self.popoverBodyBottom
                + footer.fittingSize.height
        }
        return topInset + column.fittingSize.height + Self.bottomInset
    }

    /// The column's top: under the page's ✕; in the popover, compact body inset below the segmented switcher.
    var topInset: CGFloat { settings == nil ? Self.avatarTop : Self.popoverBodyTop }
    static let bottomInset: CGFloat = 16

    /// The computer the Computer tab's control bar changes: a Cloud Chief's own sandbox (`agent`), else
    /// the Cloud machine a Chief of this Mac uses (`machine`), else none. `make` builds the source; a new
    /// one only when the computer changed, and again while the app had none to give.
    public func follow(agent: String?, machine: String?, make: (String?, String?) -> HomeChiefComputerControlSource?) {
        let key = ControlKey(agent: agent, machine: machine)
        guard key != controlKey else { return }
        let source = agent == nil && machine == nil ? nil : make(agent, machine)
        if source != nil || control != nil { control = source }
        controlKey = source == nil ? nil : key
    }

    /// The avatar the Home header shows.
    public func setAvatar(picture: NSImage?, text: String?) {
        avatar.show(picture: picture, text: text)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        followVisibility()
        applyGateFill()
    }

    /// A parked pane tab stays in the window, hidden: it reads nothing until it shows again.
    public override func viewDidHide() {
        super.viewDidHide()
        followVisibility()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        followVisibility()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyGateFill()
    }

    /// Opens on screen (the computer and the card's sections read) and closes off it, keeping a name
    /// being edited.
    func followVisibility() {
        let open = hostShows && window != nil && !isHiddenOrHasHiddenAncestor
        guard open != isOpen else { return }
        isOpen = open
        if open {
            if settings == nil { computer.open() }
            settings?.connections.open()
            settings?.refresh()
        } else {
            computer.close()
            settings?.commitEditing()
            settings?.cardClosed()
            inputs.cancel()
        }
        refresh()
    }

    /// Keeps the settings body visible in the popover (Computer screen was removed).
    func syncSettingsVisibility() {
        guard let settings else { return }
        if settings.isHidden { settings.isHidden = false }
    }

    /// Shows the selected tab and, on the expanded page's Computer tab, the screen or why there is none.
    public func refresh() {
        let nextName = name()
        if nameLabel.stringValue != nextName { nameLabel.stringValue = nextName }
        let nextPlace = place()
        if placeLabel.stringValue != nextPlace { placeLabel.stringValue = nextPlace }
        if let settings {
            if !details.isHidden { details.isHidden = true }
            if !computerPane.isHidden { computerPane.isHidden = true }
            if computer.watchesScreen { computer.watchesScreen = false }
            if !gateBox.isHidden { gateBox.isHidden = true }
            if !controlBar.isHidden { controlBar.isHidden = true }
            shownGate = nil
            planRetry.succeeded()
            settings.showSection(.settings)
            syncSettingsVisibility()
            let shape = ShapeKey.popover(settingsHidden: settings.isHidden)
            if shape != shownShape {
                shownShape = shape
                onResize()
            }
            return
        }
        let tab = tabs.selected
        let hideDetails = tab != .details
        if details.isHidden != hideDetails { details.isHidden = hideDetails }
        let hideComputer = tab != .computer
        if computerPane.isHidden != hideComputer { computerPane.isHidden = hideComputer }
        let watch = tab == .computer
        if computer.watchesScreen != watch { computer.watchesScreen = watch }
        // The app's plan read, or the Cloud service's own answer for this Chief (it holds before the app's read answers).
        let gate = Self.gate(paid: paid() || computer.entitled, cloudChief: cloudChief(), hasComputer: computer.shown != nil,
                             machine: false, setsUp: setsUpLocally,
                             planUnreadable: !computer.entitled && planError() != nil)
        shownGate = gate
        let hideGate = gate == nil
        if gateBox.isHidden != hideGate { gateBox.isHidden = hideGate }
        showGate(gate)
        followPlanRead(gate)
        controlBar.redraw()
        followControl()
        let shape = ShapeKey.expanded(tab: tab, gate: gate, controlHidden: controlBar.isHidden)
        if shape != shownShape {
            shownShape = shape
            onResize()
        }
    }

    @objc func closeTab() { onClose() }
    @objc func openSettings() { onSettings() }
}
