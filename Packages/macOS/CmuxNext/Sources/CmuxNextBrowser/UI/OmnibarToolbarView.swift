public import AppKit
import CmuxNextDesign

/// The browser toolbar's omnibar row for a surface that is not a browser page: the New Tab page
/// shows it on top (cx-e2aa), so Cmd-L there types an address in the same omnibar a browser tab
/// has (one implementation: `AddressBarView`, its suggestions and its state machine). The bar sits
/// at the toolbar's height, top padding and side insets; its suggestion card opens flush under it,
/// clipped to `cardClip`. The cursor follows the browser toolbar's rules (`ArrowCursorView`,
/// `OmnibarPointer`).
///
/// With `navigation` the row also has the browser toolbar's Back, Forward and Reload buttons, at
/// the browser's place and size, for a surface that navigates like a page (the Markdown tab). The
/// owner says what they do (``onBack``, ``onForward``, ``onReload``) and when they are enabled
/// (``setNavigation(canGoBack:canGoForward:canReload:)``).
public final class OmnibarToolbarView: ArrowCursorView {
    private struct NavigationKey: Equatable {
        let canGoBack: Bool
        let canGoForward: Bool
        let canReload: Bool
    }

    public let addressBar: AddressBarView
    /// The surface the suggestion card is clipped to (the page under the row); the window when nil.
    public weak var cardClip: NSView?
    /// Back, Forward and Reload; nil without `navigation`.
    public var backButton: NSButton? { back }
    public var forwardButton: NSButton? { forward }
    public var reloadButton: NSButton? { reload }
    /// What Back, Forward and Reload do; each runs only while its button is enabled.
    public var onBack: (() -> Void)?
    public var onForward: (() -> Void)?
    public var onReload: (() -> Void)?

    private let back: ChromeIconButton?
    private let forward: ChromeIconButton?
    private let reload: ChromeIconButton?
    var hasButtons: Bool { back != nil }
    /// The row's place in its pane's tab row (`OmnibarToolbarView+TabRow.swift`).
    var tabRow = TabRow()
    /// The row heads its surface (false: `browser.toolbarPosition` puts it under the page). Only a row at the top takes
    /// its pane's tab row (``OmnibarPlacement/compact``).
    public var sitsAtTop = true {
        didSet { if sitsAtTop != oldValue { tabRow.onChange?() } }
    }

    public static let backIdentifier = "omnibar.toolbar.back"
    public static let forwardIdentifier = "omnibar.toolbar.forward"
    public static let reloadIdentifier = "omnibar.toolbar.reload"

    /// The pane shows its tab strip right above this row (``ToolbarEdgeHosting/meetsTabStrip``, through its host): the open
    /// card reaches up to its tabs (`OmnibarStyle.cardTopOutset`), so the bar measures its reach again.
    public var meetsTabStrip = false {
        didSet { if meetsTabStrip != oldValue { addressBar.needsLayout = true; needsLayout = true } }
    }
    /// Whether the row is a pane's toolbar row, under its tab strip, with the pane chrome's gaps (``OmnibarStyle/barTop(scale:withButtons:)``).
    /// A window's own location row (the popup window's) is not: its bar is centered in the row its host sizes.
    private let paneRow: Bool
    private var appliedNavigationKey: NavigationKey?
    private var appliedBackingScale: CGFloat?
    var navigationApplyCount = 0
    var backingReapplyCount = 0

    /// - Parameter paneRow: false for a location row of a window's own (the popup window's), which no tab strip or pane
    ///   outline borders: the bar is centered in the row, with none of the pane chrome's gaps.
    public init(suggestionEngine: OmniboxSuggestionEngine, navigation: Bool = false, paneRow: Bool = true) {
        self.paneRow = paneRow
        addressBar = AddressBarView(suggestionEngine: suggestionEngine)
        // The browser toolbar's buttons: Chromium's plain arrows, no tooltip that repeats the name.
        back = navigation ? ChromeIconButton(icon: .browserToolbarBack, label: Strings.back, action: nil, target: nil, toolbar: true, toolTip: false) : nil
        forward = navigation ? ChromeIconButton(icon: .browserToolbarForward, label: Strings.forward, action: nil, target: nil, toolbar: true, toolTip: false) : nil
        reload = navigation ? ChromeIconButton(icon: .browserToolbarReload, label: Strings.reload, action: nil, target: nil, toolbar: true, toolTip: false) : nil
        super.init(frame: .zero)
        // The row is `preferredHeight` tall unless its host sets a height (the popup window's row).
        setContentHuggingPriority(.defaultHigh, for: .vertical)
        setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
        // Both layouts below end here: the row follows density and `browser.omnibar.*` sizes live.
        defer {
            density.update { [weak self] in
                guard let self else { return }
                let height = preferredHeight
                if height != shownHeight {
                    shownHeight = height
                    invalidateIntrinsicContentSize()
                }
            }
            density.start()
        }
        // The bar lays itself out with constraints (it turns off autoresizing), so the row places
        // it the same way, as the browser toolbar does.
        addSubview(addressBar)
        let withButtons = navigation
        let atEnd = density.bind(addressBar.trailingAnchor.constraint(equalTo: trailingAnchor)) { -OmnibarStyle.toolbarInset }
        tabRow.atEnd = atEnd
        tabRow.edge = addressBar.trailingAnchor.constraint(equalTo: leadingAnchor)
        NSLayoutConstraint.activate([
            atEnd,
            density.bind(addressBar.topAnchor.constraint(equalTo: topAnchor)) { [weak self, paneRow] in
                if let top = self?.tabRow.places?.barTop { return top } // in the tab row: centered on the tabs
                let scale = OmnibarStyle.scale(of: self)
                guard paneRow else { return (OmnibarStyle.rowContentHeight(scale: scale, withButtons: withButtons) - OmnibarStyle.barHeight(scale: scale)) / 2 }
                return OmnibarStyle.barTop(scale: scale, withButtons: withButtons)
            },
            density.bind(addressBar.heightAnchor.constraint(equalToConstant: 0)) { [weak self] in OmnibarStyle.barHeight(scale: OmnibarStyle.scale(of: self)) },
        ])
        guard let back, let forward, let reload else {
            density.bind(addressBar.leadingAnchor.constraint(equalTo: leadingAnchor)) { OmnibarStyle.toolbarInset }.isActive = true
            return
        }
        back.setAccessibilityIdentifier(Self.backIdentifier)
        forward.setAccessibilityIdentifier(Self.forwardIdentifier)
        reload.setAccessibilityIdentifier(Self.reloadIdentifier)
        for (button, action) in [(back, #selector(goBack)), (forward, #selector(goForward)), (reload, #selector(reloadPage))] {
            button.target = self
            button.action = action
        }
        // The browser toolbar's navigation group (BrowserChromeView.buildLayout): leading, on the
        // omnibar's vertical center, one bar margin before the field.
        let navigationGroup = NSStackView(views: [back, forward, reload])
        navigationGroup.translatesAutoresizingMaskIntoConstraints = false
        navigationGroup.setHuggingPriority(.required, for: .horizontal)
        addressBar.setContentHuggingPriority(.init(1), for: .horizontal)
        addSubview(navigationGroup)
        navigationGroup.spacing = OmnibarStyle.buttonSpacing(scale: OmnibarStyle.scale(of: self))
        density.update { [weak self] in navigationGroup.spacing = OmnibarStyle.buttonSpacing(scale: OmnibarStyle.scale(of: self)) }
        NSLayoutConstraint.activate([
            density.bind(navigationGroup.leadingAnchor.constraint(equalTo: leadingAnchor)) { [weak self] in self?.tabRow.places?.offer.leading ?? OmnibarStyle.toolbarInset },
            navigationGroup.centerYAnchor.constraint(equalTo: addressBar.centerYAnchor),
            density.bind(addressBar.leadingAnchor.constraint(equalTo: navigationGroup.trailingAnchor)) { OmnibarStyle.barMargin },
        ])
        setNavigation(canGoBack: false, canGoForward: false, canReload: false)
    }

    /// Enables Back, Forward and Reload (a row without `navigation` ignores it).
    public func setNavigation(canGoBack: Bool, canGoForward: Bool, canReload: Bool) {
        guard hasButtons else { return }
        let key = NavigationKey(canGoBack: canGoBack, canGoForward: canGoForward, canReload: canReload)
        guard appliedNavigationKey != key
            || back?.isEnabled != canGoBack
            || forward?.isEnabled != canGoForward
            || reload?.isEnabled != canReload else { return }
        appliedNavigationKey = key
        navigationApplyCount += 1
        if back?.isEnabled != canGoBack { back?.isEnabled = canGoBack }
        if forward?.isEnabled != canGoForward { forward?.isEnabled = canGoForward }
        if reload?.isEnabled != canReload { reload?.isEnabled = canReload }
    }

    @objc private func goBack() { onBack?() }
    @objc private func goForward() { onForward?() }
    @objc private func reloadPage() { onReload?() }

    /// Re-applies the metrics when the density changes (`DensityBinding`).
    let density = DensityBinding()
    /// The height `intrinsicContentSize` last reported.
    private var shownHeight: CGFloat?

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The browser toolbar row's height on this window's pixel grid (else the main screen's).
    public var preferredHeight: CGFloat {
        if let row = tabRow.places { return row.offer.height } // in the tab row: the row's height
        let scale = OmnibarStyle.scale(of: self)
        guard paneRow else { return OmnibarStyle.rowContentHeight(scale: scale, withButtons: hasButtons) }
        return OmnibarStyle.toolbarHeight(scale: scale, withButtons: hasButtons)
    }

    /// The row's height (`preferredHeight`); a density or `browser.omnibar.*` size change
    /// invalidates it, so a host that leaves the height to the row (the Markdown tab) follows live.
    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: preferredHeight)
    }

    /// The window's pixel grid snaps the height.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let nextHeight = preferredHeight
        if shownHeight != nextHeight {
            shownHeight = nextHeight
            invalidateIntrinsicContentSize()
        }
    }

    nonisolated public override var isFlipped: Bool { true }

    /// A move to a screen with another scale snaps the omnibar's top again.
    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = OmnibarStyle.scale(of: self)
        guard appliedBackingScale != scale else { return }
        appliedBackingScale = scale
        backingReapplyCount += 1
        density.reapply()
    }

    public override func layout() {
        super.layout()
        addressBar.followLayout()
    }
}
