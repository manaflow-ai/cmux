public import AppKit
public import CmuxNextCompat
import CmuxNextDesign

/// Content of a window that has no workspace yet. The window opens at
/// launch with this view, so the app is never windowless while the daemon
/// is slow or unreachable. While connecting it is the empty main pane beside the
/// sidebar, as the window looks without a workspace (no cmux mark: the window must look
/// usable at once, cx-r650e). Automatic startup and restoration show no connection chatter.
/// Once the startup deadline passes, the existing failure state offers Retry Now and, for a
/// stuck owner, Restart cmux-tui, with Copy Details for the raw error.
public final class DaemonConnectingView: NSView {
    let mark = LaunchMarkView()
    private let titleLabel = ChromeLabel(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let copyDetailsButton = ThemedBezelButton(title: "", target: nil, action: nil)
    private let recoveryControls: DaemonRecoveryControls?
    private let recovery: (any DaemonRecoveryControlling)?
    /// Follows ``DaemonRecovery/restoring`` (about every 5 s while an owner restores); ends after this view is gone.
    private var restoreObservation: Task<Void, Never>?
    /// The failure's raw text, for Copy Details.
    private var failureDetails = ""
    /// Copy Details' write (tests read it instead of the clipboard).
    var copyToClipboard: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedContentKey: Equatable {
        let title: String
        let titleAlpha: CGFloat
        let detail: String
        let detailHidden: Bool
        let failureDetails: String
        let copyHidden: Bool
        let controlsOffered: Bool
        let shouldRevealMark: Bool
    }

    private(set) var currentState: (any DaemonRecoveryStartupState)?
    private var appliedColorKey: ColorKey?
    private var appliedContentKey: AppliedContentKey?
    var onApplyThemeColors: (@MainActor () -> Void)?
    var onApplyContent: (@MainActor () -> Void)?

    public convenience override init(frame: NSRect) {
        self.init(frame: frame, clock: ContinuousClock())
    }

    public convenience init(frame: NSRect, recovery: any DaemonRecoveryControlling) {
        self.init(frame: frame, clock: ContinuousClock(), recovery: recovery)
    }

    /// - Parameters:
    ///   - clock: Kept for callers that inject the startup clock.
    ///   - recovery: The local daemon's Retry Now and Restart; nil shows neither.
    init(frame: NSRect, clock: any Clock<Duration>, recovery: (any DaemonRecoveryControlling)? = nil) {
        recoveryControls = recovery.map(DaemonRecoveryControls.init(recovery:))
        self.recovery = recovery
        super.init(frame: frame)
        // Layer-backed, so the status line's fade sets its model alpha at once.
        wantsLayer = true
        titleLabel.font = Typography.body
        titleLabel.alignment = .center
        detailLabel.font = Typography.caption
        detailLabel.alignment = .center
        detailLabel.maximumNumberOfLines = 4
        detailLabel.isSelectable = true
        detailLabel.focusRingType = .none
        copyDetailsButton.title = DaemonRecoveryStrings.copyDetails
        copyDetailsButton.controlSize = .small
        copyDetailsButton.target = self
        copyDetailsButton.action = #selector(copyDetails)
        copyDetailsButton.isHidden = true
        var views: [NSView] = [mark, titleLabel, detailLabel]
        if let recoveryControls { views.append(recoveryControls) }
        let stack = NSStackView(views: views + [copyDetailsButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = Metrics.space2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: Metrics.space4),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        applyUnavailable(nil)
        guard let recovery else { return }
        // task-owner: ends after this view is gone (weak self), at the recovery's next change
        restoreObservation = Task { [weak self, recovery] in
            for await _ in ObservationStream({ recovery.restoring }) {
                guard let self else { return }
                self.applyUnavailable(self.currentState?.recoveryUnavailable)
            }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeColors()
    }

    private func applyThemeColors() {
        performWithTheme {
            let secondary = Palette.textSecondary
            let key = ColorKey(secondary)
            if let key, appliedColorKey == key { return }
            titleLabel.textColor = secondary
            detailLabel.textColor = secondary
            appliedColorKey = key
            onApplyThemeColors?()
        }
    }

    public func apply(_ state: any DaemonRecoveryStartupState) {
        currentState = state
        applyUnavailable(state.recoveryUnavailable)
    }

    private func applyUnavailable(_ unavailable: DaemonRecoveryUnavailable?) {
        let key: AppliedContentKey
        if let unavailable {
            let refusals = recovery?.refusalCopy ?? DaemonRecoveryStrings.defaultRefusals
            let baseTitle: String
            let detail: String
            if case .sessionRestoreTimedOut = unavailable.reason {
                // The service started; it is still restoring terminals.
                baseTitle = refusals.daemonRestoreTimedOut()
                detail = ""
            } else {
                baseTitle = DaemonRecoveryStrings.serviceUnavailable
                detail = Self.plainReason(unavailable, hasCustomRefusals: recovery != nil, refusals: refusals) ?? ""
            }
            let title = if let restoring = recovery?.restoring {
                // After the failure deadline, explain a restore that still needs recovery.
                refusals.restoringSessions(restoring.waitedMs)
            } else {
                baseTitle
            }
            key = AppliedContentKey(title: title, titleAlpha: 1, detail: detail, detailHidden: detail.isEmpty,
                                    failureDetails: unavailable.details, copyHidden: false, controlsOffered: true,
                                    shouldRevealMark: true)
        } else {
            // Connected or connecting: no status line (cx-r650e).
            key = AppliedContentKey(title: "", titleAlpha: 0, detail: "", detailHidden: true,
                                    failureDetails: failureDetails, copyHidden: true, controlsOffered: false,
                                    shouldRevealMark: false)
        }
        if appliedContentKey == key, !key.shouldRevealMark || mark.isRevealed { return }
        if key.shouldRevealMark, !mark.isRevealed { mark.reveal() }
        titleLabel.stringValue = key.title
        titleLabel.alphaValue = key.titleAlpha
        detailLabel.stringValue = key.detail
        detailLabel.isHidden = key.detailHidden
        failureDetails = key.failureDetails
        copyDetailsButton.isHidden = key.copyHidden
        recoveryControls?.isOffered = key.controlsOffered
        setAccessibilityLabel([key.title, key.detail].filter { !$0.isEmpty }.joined(separator: ". "))
        appliedContentKey = key
        onApplyContent?()
    }

    var titleText: String { titleLabel.stringValue }

    /// What the user can expect, in plain words, or nil when no advice would be true (another
    /// app serves the socket, a bad launch tag): Copy Details carries the specifics.
    private static func plainReason(_ unavailable: DaemonRecoveryUnavailable, hasCustomRefusals: Bool,
                                    refusals: DaemonRecoveryRefusalCopy) -> String? {
        switch unavailable.reason {
        case .binaryNotFound: DaemonRecoveryStrings.reinstall
        case .unsupportedProtocol: refusals.restartToUpdateDaemon()
        case .describeError(let fallback): hasCustomRefusals ? refusals.describe(unavailable.error) : fallback
        case .sessionRestoreTimedOut: refusals.describe(unavailable.error)
        case .endpointBlocked(let reason): reason
        case .permanent: nil
        case .retrying: DaemonRecoveryStrings.retrying
        }
    }

    @objc private func copyDetails() {
        copyToClipboard([failureDetails, recoveryControls?.restartFailure].compactMap { $0 }.joined(separator: "\n"))
    }
}
