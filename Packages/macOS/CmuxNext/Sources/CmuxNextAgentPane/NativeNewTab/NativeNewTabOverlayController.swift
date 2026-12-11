public import AppKit
import CmuxNextDesign
import QuartzCore

/// Owns the single pre-warmed native Swift floating New Tab overlay.
///
/// Presenting on `Cmd-T` creates no tab and no web view: it adopts the active window's
/// `ThemeScope`, positions the floating glass panel in the upper third, binds a
/// ``NativeNewTabModel`` backed by Rust's `cmux-home-rules::newtab` search/filter/rank engine,
/// and focuses the text field synchronously in the same main-actor turn. A real tab is created
/// only when the user submits or picks a row.
@MainActor
public final class NativeNewTabOverlayController {
    /// Width of the floating card (matches ``NativeNewTabView/maxCardWidth``).
    static let cardWidth: CGFloat = 640
    static let topOffsetRatio: CGFloat = 0.22
    static let minimumTopOffset: CGFloat = 56
    static let maximumTopOffset: CGFloat = 156

    public private(set) var isVisible = false
    /// The active floating panel while visible, or nil when hidden.
    public var visiblePanel: NSWindow? { isVisible ? panel : nil }
    /// The parent document window the overlay is currently over, or nil when hidden.
    public var visibleParentWindow: NSWindow? { isVisible ? parentWindow : nil }
    /// Called synchronously when the overlay opens (`true`) or closes (`false`) so the window's
    /// focus coordinator can push/pop the overlay before any key-window transition.
    public var onVisibilityChange: ((Bool, NSWindow?) -> Void)?

    private var panel: NativeNewTabOverlayPanel?
    private var contentView: NativeNewTabOverlayContentView?
    private weak var parentWindow: NSWindow?
    private var model: NativeNewTabModel?
    private var lastAnchorWidth: CGFloat = NativeNewTabOverlayController.cardWidth

    public init() {}

    /// Pre-creates the panel, glass surface, and pooled row views after the first frame so the
    /// very first `Cmd-T` pays zero window-server or view-hierarchy setup cost.
    public func prepare() {
        guard panel == nil else { return }
        _ = ensurePanel()
    }

    /// Whether `window` is this overlay's floating panel.
    public func owns(_ window: NSWindow) -> Bool { window === panel }

    /// Toggles or presents the floating overlay from a fresh context.
    /// Returns `true` when `enabled` is true and the overlay handled the invocation.
    @discardableResult
    public func openOrToggle(
        enabled: Bool,
        reusingShown: Bool,
        window: NSWindow?,
        anchor: NSView?,
        makeModel: () -> NativeNewTabModel,
        afterPresent: (NativeNewTabModel) -> Void
    ) -> Bool {
        guard enabled else { return false }
        if isVisible {
            if !reusingShown {
                dismiss(restoringKey: true)
                return true
            }
            let target = Self.topWindow(window)
            if target == nil || target === parentWindow {
                panel?.makeKeyAndOrderFront(nil)
                contentView?.focusField()
                return true
            }
        }
        let model = makeModel()
        present(relativeTo: window, anchor: anchor, model: model)
        afterPresent(model)
        return true
    }

    /// Shows the overlay over `window` (centered on `anchor` when given), wired to `model`.
    public func present(
        relativeTo window: NSWindow?,
        anchor: NSView? = nil,
        model: NativeNewTabModel,
        toggleIfVisible: Bool = false
    ) {
        if isVisible, toggleIfVisible {
            dismiss(restoringKey: true)
            return
        }
        let app = NSApplication.shared
        let parent = Self.topWindow(window ?? app.keyWindow.flatMap { [weak self] in $0 === self?.panel ? nil : $0 })
            ?? Self.topWindow(app.mainWindow)

        let (panel, content) = ensurePanel()
        let wasVisible = isVisible
        let previousParent = parentWindow

        // Bind and size before setting `isVisible = true` so `bind`'s initial render does not
        // trigger a premature `resizePanelPinnedToTop` against the previous anchor geometry.
        isVisible = false
        self.model?.dismissSessionOnly()
        self.model = model
        model.onDismiss = { [weak self] in self?.dismiss(restoringKey: true) }

        (parent?.themeScope ?? .app).adopt(panel)
        let availableWidth = Self.availableWidth(for: parent, anchor: anchor)
        lastAnchorWidth = availableWidth
        content.bind(model)

        let cardSize = content.preferredCardSize(maxWidth: availableWidth)
        let targetFrame = Self.panelFrame(for: parent, anchor: anchor, cardSize: cardSize)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(targetFrame, display: false)
        panel.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()

        parentWindow = parent
        isVisible = true
        if !wasVisible {
            onVisibilityChange?(true, parent)
        } else if previousParent !== parent {
            onVisibilityChange?(false, previousParent)
            onVisibilityChange?(true, parent)
        }

        if let parent, panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        if panel.alphaValue < 1 { panel.alphaValue = 1 }
        panel.makeKeyAndOrderFront(nil)
        content.focusField()
    }

    /// Hides the overlay immediately, drops its Rust search session, and restores key focus to the
    /// parent window when `restoringKey` is true.
    public func dismiss(restoringKey: Bool = true) {
        guard isVisible, let panel else { return }
        isVisible = false
        let previousParent = parentWindow
        parentWindow = nil

        model?.onDismiss = nil
        model?.dismissSessionOnly()
        model = nil
        contentView?.unbind()

        onVisibilityChange?(false, previousParent)

        if restoringKey, panel.isKeyWindow, let previousParent, previousParent.isVisible {
            previousParent.makeKey()
        }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    // MARK: - Panel & Geometry

    private func ensurePanel() -> (NativeNewTabOverlayPanel, NativeNewTabOverlayContentView) {
        if let panel, let contentView { return (panel, contentView) }
        let initialCardSize = CGSize(width: Self.cardWidth, height: NativeNewTabOverlayContentView.headerHeight)
        let style = PopupStyle.standard
        let windowSize = style.windowFrame(forCard: CGRect(origin: .zero, size: initialCardSize)).size
        let panel = NativeNewTabOverlayPanel(size: windowSize)
        let content = NativeNewTabOverlayContentView()
        content.onPreferredHeightChange = { [weak self, weak panel] cardHeight in
            guard let self, let panel, self.isVisible else { return }
            self.resizePanelPinnedToTop(panel, cardHeight: cardHeight)
        }
        let glass = Glass.makeOverlayPanel(
            content: content,
            cornerRadius: style.cornerRadius,
            tone: .neutralGlass(.transient)
        )
        panel.adoptPopupStyle(card: glass)
        panel.capturesKeyEquivalent = { Self.isCapturedCommandChord($0) }
        panel.keyHandler = { [weak self] event in self?.handleKeyDown(event) ?? false }
        panel.onBecomeKey = { [weak content] in content?.focusField() }
        panel.onResignKey = { [weak self] in self?.dismiss(restoringKey: false) }
        panel.onKeyElsewhere = { [weak self] in self?.dismiss(restoringKey: false) }
        panel.contentView?.layoutSubtreeIfNeeded()
        self.panel = panel
        self.contentView = content
        return (panel, content)
    }

    private func resizePanelPinnedToTop(_ panel: NativeNewTabOverlayPanel, cardHeight: CGFloat) {
        let style = PopupStyle.standard
        let width = min(Self.cardWidth, max(360, lastAnchorWidth - 32))
        let newWindowSize = style.windowFrame(forCard: CGRect(origin: .zero, size: CGSize(width: width, height: cardHeight))).size
        var frame = panel.frame
        guard abs(frame.height - newWindowSize.height) > 0.5 || abs(frame.width - newWindowSize.width) > 0.5 else { return }
        frame.origin.y += frame.height - newWindowSize.height
        frame.size = newWindowSize
        if let screen = panel.screen ?? parentWindow?.screen ?? NSScreen.main {
            let visible = screen.visibleFrame
            if frame.minY < visible.minY + 12 {
                frame.origin.y = visible.minY + 12
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(frame, display: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    private static func isCapturedCommandChord(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() else { return false }
        return chars == "1" || chars == "2" || chars == "3" || chars == "w"
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard isVisible, let model else { return false }
        // Let active IME composition own Esc, Tab, arrow keys, and Return.
        if let editor = panel?.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 53: // Escape
            dismiss(restoringKey: true)
            return true
        case 48: // Tab / Shift-Tab cycles Terminal | Browser | Agent
            guard flags.subtracting(.shift).isEmpty else { return false }
            model.cycleKind(reverse: flags.contains(.shift))
            contentView?.render()
            return true
        case 125: // Down Arrow
            guard flags.isEmpty else { return false }
            model.move(1)
            contentView?.render()
            return true
        case 126: // Up Arrow
            guard flags.isEmpty else { return false }
            model.move(-1)
            contentView?.render()
            return true
        case 36, 76: // Return / Enter
            guard flags.isEmpty else { return false }
            model.commit(event: event)
            return true
        default:
            break
        }
        if flags == .control, let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "n":
                model.move(1)
                contentView?.render()
                return true
            case "p":
                model.move(-1)
                contentView?.render()
                return true
            default:
                break
            }
        }
        if flags == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "1":
                model.kind = .terminal
                contentView?.render()
                return true
            case "2":
                model.kind = .browser
                contentView?.render()
                return true
            case "3":
                model.kind = .agent
                contentView?.render()
                return true
            case "w":
                dismiss(restoringKey: true)
                return true
            default:
                break
            }
        }
        return false
    }

    private static func topWindow(_ window: NSWindow?) -> NSWindow? {
        var current = window
        while let parent = current?.parent { current = parent }
        return current
    }

    private static func availableWidth(for parent: NSWindow?, anchor: NSView?) -> CGFloat {
        if let anchor, anchor.window != nil {
            let rect = anchor.convert(anchor.bounds, to: nil)
            if rect.width > 200 { return rect.width }
        }
        if let parent { return parent.frame.width }
        return NSScreen.main?.visibleFrame.width ?? 1200
    }

    private static func panelFrame(for parent: NSWindow?, anchor: NSView?, cardSize: CGSize) -> NSRect {
        let style = PopupStyle.standard
        let referenceRect: NSRect
        if let anchor, let win = anchor.window {
            referenceRect = win.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        } else if let parent {
            referenceRect = parent.frame
        } else {
            referenceRect = NSScreen.main?.visibleFrame ?? NSRect(x: 200, y: 200, width: 1200, height: 800)
        }

        let topOffset = min(Self.maximumTopOffset, max(Self.minimumTopOffset, floor(referenceRect.height * Self.topOffsetRatio)))
        let cardX = floor(referenceRect.midX - cardSize.width / 2)
        let cardY = floor(referenceRect.maxY - topOffset - cardSize.height)
        var frame = style.windowFrame(forCard: NSRect(x: cardX, y: cardY, width: cardSize.width, height: cardSize.height))

        if let visible = (parent?.screen ?? NSScreen.main)?.visibleFrame {
            if frame.maxX > visible.maxX - 8 { frame.origin.x = visible.maxX - 8 - frame.width }
            if frame.minX < visible.minX + 8 { frame.origin.x = visible.minX + 8 }
            if frame.maxY > visible.maxY - 8 { frame.origin.y = visible.maxY - 8 - frame.height }
            if frame.minY < visible.minY + 8 { frame.origin.y = visible.minY + 8 }
        }
        return frame
    }
}
