public import AppKit
import CmuxNextDesign

/// Connected Devices as a popover: ``TerminalConnectedDevicesView`` on the menu glass
/// (`Glass.makeMenuPanel`) in a popup of the shared native host (`NativePopupHost`), in the theme of
/// the terminal it opens from. It opens under the dimensions chip, trailing-aligned with it (the
/// chip sits at the pane's top-trailing corner), or under the pane's top-trailing corner when the
/// tab's Connected Devices… opens it with no chip; it closes on a click outside, Escape, the chip
/// again, or the window moving away (Apple HIG, Popovers: "Close a popover when people click or tap
/// outside its bounds").
@MainActor
public final class TerminalConnectedDevicesPopover {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct AppliedThemeKey: Equatable {
        let material: OverlayMaterial
        let isDark, drawsLines: Bool
        let scale: CGFloat
        let opaqueOverlayLift, cardOpacity: Double
        let glassTint, windowBackground, textPrimary, textSecondary, hoverFill, separator: ColorKey
    }

    private struct PlacementKey: Equatable {
        let anchorScreenRect: CGRect
        let size: CGSize
        let windowNumber: Int
    }

    public let content = TerminalConnectedDevicesView()
    /// The popover closed (a dismiss or ``close()``).
    public var onClose: () -> Void = {}
    private let popup = NativePopupHost(panel: NativePopupPanel(identifier: "cmux.terminal.connectedDevices"))
    private let card: OverlaySurfaceView
    private weak var anchor: NSView?
    private var anchorRect: CGRect?
    private var appliedThemeKey: AppliedThemeKey?
    private var lastPlacementKey: PlacementKey?
    var onApplyCardTheme: (@MainActor () -> Void)?
    var onPlacePopup: (@MainActor () -> Void)?

    public init() {
        content.translatesAutoresizingMaskIntoConstraints = false
        let body = NSView()
        body.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            content.topAnchor.constraint(equalTo: body.topAnchor),
            content.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
        card = Glass.makeMenuPanel(content: body)
        popup.panel.adoptPopupStyle(card: card)
        popup.onDismiss = { [weak self] in
            self?.lastPlacementKey = nil
            self?.onClose()
        }
        content.onResize = { [weak self] in self?.resize() }
    }

    /// The popover is on screen and not closing.
    public var isShown: Bool { popup.isShown }

    /// Opens the card under `rect` of `anchor` (its bounds when nil), in the anchor's theme. A press
    /// on `anchor` itself closes it through the anchor's own toggle, not the click monitor. Returns
    /// false when it cannot show (no visible window).
    @discardableResult
    public func show(relativeTo anchor: NSView, rect: CGRect? = nil) -> Bool {
        guard let window = anchor.window else { return false }
        self.anchor = anchor
        anchorRect = rect
        popup.panel.adoptThemeScope(of: anchor)
        applyCardThemeIfNeeded(in: anchor)
        popup.keepsOpen = { [weak anchor] event in
            guard let anchor, rect == nil, !anchor.isHiddenOrHasHiddenAncestor, event.window === anchor.window else { return false }
            return anchor.bounds.contains(anchor.convert(event.locationInWindow, from: nil))
        }
        guard place(in: window, makeKey: true) else { return false }
        // Like an NSPopover opened by a click: keys reach the card (Tab enters it, Escape closes it),
        // with no focus ring until the keyboard moves there.
        popup.panel.makeFirstResponder(nil) // focus-route: the popover a click opened takes keys, like an NSPopover
        return true
    }

    public func close() {
        lastPlacementKey = nil
        popup.hide()
    }

    private func applyCardThemeIfNeeded(in anchor: NSView) {
        let material = card.material
        let isDark = anchor.themeTokens.isDark
        let drawsLines = Borders.drawsLines
        let scale = anchor.window?.backingScaleFactor ?? 2
        let opaqueOverlayLift = ChromeTunables.opaqueOverlayLift.value
        let cardOpacity = ChromeTunables.cardOpacity.value
        let shouldApply: Bool = anchor.performWithTheme {
            let key = AppliedThemeKey(
                material: material, isDark: isDark, drawsLines: drawsLines, scale: scale,
                opaqueOverlayLift: opaqueOverlayLift, cardOpacity: cardOpacity,
                glassTint: ColorKey(Palette.glassTint), windowBackground: ColorKey(Palette.windowBackground),
                textPrimary: ColorKey(Palette.textPrimary), textSecondary: ColorKey(Palette.textSecondary),
                hoverFill: ColorKey(Palette.hoverFill), separator: ColorKey(Palette.separator)
            )
            guard appliedThemeKey != key else { return false }
            appliedThemeKey = key
            return true
        }
        guard shouldApply else { return }
        card.applyTheme()
        onApplyCardTheme?()
    }

    /// The content's height changed: the card follows it while shown.
    func resize() {
        guard popup.isShown, let window = anchor?.window else { return }
        _ = place(in: window, makeKey: popup.panel.isKeyWindow)
    }

    private func place(in window: NSWindow, makeKey: Bool) -> Bool {
        guard let anchor else { return false }
        let local = anchorRect ?? anchor.bounds
        let screenRect = window.convertToScreen(anchor.convert(local, to: nil))
        let size = CGSize(width: TerminalConnectedDevicesView.width, height: content.fittingHeight())
        let key = PlacementKey(anchorScreenRect: screenRect, size: size, windowNumber: window.windowNumber)
        if popup.isShown, lastPlacementKey == key, (!makeKey || popup.panel.isKeyWindow) { return true }
        let shown = popup.show(size: size, anchor: screenRect, in: window, preferred: .below, trailing: true, makeKey: makeKey) != nil
        if shown {
            lastPlacementKey = key
            onPlacePopup?()
        }
        return shown
    }

    /// The card's frame on screen while shown (tests).
    var cardFrame: CGRect { popup.cardFrame }
}
