public import AppKit
import CmuxNextDesign
import CmuxNextHomeModel

/// Under the Chief's screen in the profile's Computer tab and on its expanded page: who drives the
/// computer, and the one button that changes it (Chief computer take-over). "<name> is using the
/// computer" with Take Over while the Chief drives; "You're in control" (or the Chief's own reason,
/// when it asked the person to take over) with Give Back to <name> while the person does. Hidden
/// until the owner says who holds the lease, and with no source. One rounded bar the screen's width,
/// the status at its leading edge and the button at its trailing edge (Lawrence's reference, 2026-11-04).
@MainActor
public final class HomeChiefComputerControlBar: NSStackView {
    /// What the bar shows for a lease.
    public nonisolated struct Line: Equatable, Sendable {
        public nonisolated enum Action: String, Equatable, Sendable, Decodable { case takeOver, giveBack }
        public var status: String
        public var action: Action
    }

    private nonisolated struct WireLine: Decodable {
        var status: String
        var action: Line.Action
    }

    /// The line for `state` (nil: not known yet, no line). A request from the Chief puts its reason
    /// in place of "You're in control", since that is what the person took over for.
    /// Rust's `chief_settings.controlLine` (cmux-home-rules `chief_settings/computer.rs`).
    public static func line(_ state: HomeChiefComputerControlState?, chief: String) -> Line? {
        guard let state else { return nil }
        // The name is in the localized line already; `%` doubled so the rule's formatter keeps it.
        let driving = HomeEngineStrings.computerChiefDriving(chief).replacingOccurrences(of: "%", with: "%%")
        let request = LineRequest(control: .init(holder: state.holder.rawValue, reason: state.reason), chief: chief,
                                  strings: .init(chiefDrivingFormat: driving, youDrive: HomeEngineStrings.computerYouDrive))
        do {
            let line: WireLine? = try HomeRules.call("chief_settings.controlLine", request)
            return line.map { Line(status: $0.status, action: $0.action) }
        } catch {
            return nil
        }
    }

    private nonisolated struct LineRequest: Encodable {
        struct Control: Encodable { var holder: String; var reason: String? }
        struct Strings: Encodable { var chiefDrivingFormat: String; var youDrive: String }
        var control: Control
        var chief: String
        var strings: Strings
    }

    let status = ThemedLabel(wrappingLabelWithString: "")
    let button = HomeChiefActionButton(title: "", primary: false, height: 26)
    /// The Chief's name, for the status and Give Back to <name>.
    var chief: () -> String = { "" }
    /// The lease's owner; nil hides the bar. Setting it starts following the lease.
    var source: HomeChiefComputerControlSource? {
        didSet { follow() }
    }
    /// Runs before Give Back asks the owner: the person's queued inputs are dropped and the one in
    /// flight lands first, so none reaches the computer after it is handed back.
    var beforeGiveBack: () async -> Void = {}
    /// The lease changed (the screen takes input only while the person holds it).
    var onChange: () -> Void = {}
    /// The line on show; nil while hidden (tests).
    private(set) var shown: Line?
    /// Why the last Take Over or Give Back did not go through; cleared by the next lease change.
    private var failed = false
    struct FillState: Equatable {
        let backgroundColor: CGColor
        let borderColor: CGColor
        let borderWidth: CGFloat
    }
    struct RedrawKey: Equatable {
        let hasSource: Bool
        let state: HomeChiefComputerControlState?
        let chief: String
        let failed: Bool
        let isBusy: Bool
        let language: String?
    }
    /// A Take Over or Give Back on its way.
    private var busy: Task<Void, Never>?
    private var token: AnyObject?
    private(set) var appliedFillState: FillState?
    private(set) var appliedRedrawKey: RedrawKey?

    public init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        // The status takes the free width, so the button sits at the trailing edge (gravity areas would pack both leading).
        distribution = .fill
        spacing = Metrics.space2
        edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        wantsLayer = true
        layer?.cornerRadius = HomeChiefComputerSection.screenCorner
        layer?.cornerCurve = .continuous
        setAccessibilityIdentifier("cmux.home.chief.computer.control")
        status.font = Typography.system(size: TypeScale.detail, weight: TypeScale.regular)
        status.ink = .primary
        status.maximumNumberOfLines = 2
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.setAccessibilityIdentifier("cmux.home.chief.computer.control.status")
        button.target = self
        button.action = #selector(clicked)
        button.setAccessibilityIdentifier("cmux.home.chief.computer.control.button")
        addArrangedSubview(status)
        addArrangedSubview(button)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyFill()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFill()
    }

    /// The bar's V3 surface (`Palette.groupFill` + hairline border), in its view's theme.
    private func applyFill() {
        let borderWidth = Metrics.lineWidth(1 / (window?.backingScaleFactor ?? 2))
        performWithTheme {
            let bg = Palette.groupFill.cgColor
            let border = Palette.paneBorder.cgColor
            let state = FillState(backgroundColor: bg, borderColor: border, borderWidth: borderWidth)
            guard appliedFillState != state else { return }
            appliedFillState = state
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if layer?.borderColor != border { layer?.borderColor = border }
            if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
        }
    }

    /// Who holds the lease now, as the source last said.
    var state: HomeChiefComputerControlState? { source?.state() }
    /// The person holds the lease.
    var personDrives: Bool { state?.holder == .human }
    /// A Give Back is on its way: the screen takes no input from its first moment, even while the
    /// lease still says the person drives (a frame or status read must not reopen the queue).
    private(set) var givingBack = false

    private func follow() {
        token = nil
        busy?.cancel()
        busy = nil
        // A cancelled Give Back may still wait on an input that never returns: the new source starts clear.
        givingBack = false
        failed = false
        token = source?.observe { [weak self] in
            self?.failed = false
            self?.redraw()
            self?.onChange()
        }
        redraw()
        onChange()
    }

    /// Shows the source's lease (a new name too).
    func redraw() {
        let hasSource = source != nil
        let currentState = hasSource ? state : nil
        let chiefName = hasSource ? chief() : ""
        let key = RedrawKey(hasSource: hasSource, state: currentState, chief: chiefName,
                            failed: failed, isBusy: busy != nil, language: DesignSettings.shared.appLanguage)
        guard appliedRedrawKey != key else { return }
        appliedRedrawKey = key
        let line = hasSource ? Self.line(currentState, chief: chiefName) : nil
        shown = line
        let hidden = line == nil
        if isHidden != hidden { isHidden = hidden }
        guard let line else { return }
        let nextStatus = failed ? HomeEngineStrings.computerControlFailed(chiefName) : line.status
        if status.stringValue != nextStatus { status.stringValue = nextStatus }
        let nextInk: ThemeInk = failed ? .danger : .primary
        if status.ink != nextInk { status.ink = nextInk }
        let nextPrimary = line.action == .giveBack
        if button.isPrimary != nextPrimary { button.isPrimary = nextPrimary }
        let nextTitle = line.action == .takeOver ? HomeEngineStrings.computerTakeOver : HomeEngineStrings.computerGiveBack(chiefName)
        if button.title != nextTitle { button.title = nextTitle }
        let nextEnabled = busy == nil
        if button.isEnabled != nextEnabled { button.isEnabled = nextEnabled }
    }

    /// Take Over (a Cloud machine's desktop opens to drive it) or Give Back. The lease's own change
    /// redraws the bar; a refusal says so until the next change.
    @discardableResult
    func act() -> Task<Void, Never>? {
        guard let source, let line = shown, busy == nil else { return nil }
        let take = line.action == .takeOver
        if !take {
            givingBack = true
            onChange()
        }
        // task-owner: one Take Over or Give Back gesture; the button stays off until it ends
        let task = Task { [weak self] in
            do {
                if take {
                    try await source.takeOver()
                } else {
                    defer { self?.givingBack = false }
                    await self?.beforeGiveBack()
                    try await source.handBack()
                }
                if take, source.send == nil { source.openInteractive?() }
                self?.failed = false
            } catch {
                self?.failed = !Task.isCancelled
            }
            guard let self, !Task.isCancelled else { return }
            busy = nil
            redraw()
            onChange()
        }
        busy = task
        redraw()
        return task
    }

    /// An input the person sent did not reach the computer: the bar says so until the next change.
    func sendFailed() {
        failed = true
        redraw()
    }

    @objc private func clicked() { act() }
}
