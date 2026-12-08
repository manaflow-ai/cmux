public import AppKit
import CmuxNextDesign
import Foundation

/// Live native sidebar card builders for the Sidebar Cards Playground (DEV and NIGHTLY).
/// Returns real interactive sidebar views so every card state can be hovered, clicked, folded,
/// and inspected across Light and Dark appearances without fake mocks.
@MainActor
public struct SidebarCardPreviewFactory {
    public init() {}
    /// A real staged "Restart to Update" card (`SidebarUpdateCardView`), sized to `width`.
    public static func updateCard(_ card: SidebarUpdateCard, width: CGFloat) -> NSView {
        let view = SidebarUpdateCardView(frame: NSRect(x: 0, y: 0, width: width, height: SidebarUpdateCardView.height(for: card)))
        view.configure(card)
        view.layoutSubtreeIfNeeded()
        return view
    }

    /// A real sidebar notice card (`SidebarNoticeCardView`), sized to `width`.
    public static func noticeCard(_ notice: SidebarNoticeCard, width: CGFloat) -> NSView {
        let view = SidebarNoticeCardView(frame: NSRect(x: 0, y: 0, width: width, height: 80))
        view.configure(notice)
        let h = view.height(for: notice, width: width)
        view.frame = NSRect(x: 0, y: 0, width: width, height: h)
        view.layoutSubtreeIfNeeded()
        return view
    }

    /// A real native Workspace Group Editor (`SidebarGroupEditorContentView`) wrapped in sidebar card glass.
    public static func groupEditor(group: SidebarGroup, items: [[SidebarGroupEditorItem]], width: CGFloat) -> NSView {
        let content = SidebarGroupEditorContentView(frame: NSRect(x: 0, y: 0, width: width, height: 220))
        content.configure(group: group, items: items, draft: nil, palette: DesignSettings.shared.sidebarSections.groupPalette)
        let h = content.fittingHeight(forWidth: width)
        return glassCard(content, width: width, height: h, hoverClose: false)
    }

    /// Real native Sidebar Chat History (`Pinned` + `Earlier` `SidebarChatHistoryHost` blocks) stacked vertically.
    public static func chatHistory(state: SidebarChatHistoryState, width: CGFloat) -> NSView {
        let container = PreviewChatHistoryContainer(initial: state, width: width)
        return container
    }

    /// Wraps a native update card or hover popover view inside the real `CardSurfaceView` glass surface.
    public static func glassCard(_ content: NSView, width: CGFloat, height: CGFloat, hoverClose: Bool = false) -> NSView {
        PreviewGlassCardView(content: content, width: width, height: height, hoverClose: hoverClose)
    }
}

/// Interactive wrapper around `CardSurfaceView` with an optional hover-revealed close button.
@MainActor
private final class PreviewGlassCardView: NSView {
    private let surface = CardSurfaceView(cornerRadius: Metrics.cardCornerRadius)
    private let content: NSView
    private let closeButton: SidebarIconButton?
    private var tracking: NSTrackingArea?

    init(content: NSView, width: CGFloat, height: CGFloat, hoverClose: Bool) {
        self.content = content
        self.closeButton = hoverClose ? SidebarIconButton(icon: .actionClose, pointSize: { 9 }, label: "Dismiss") : nil
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        wantsLayer = true
        surface.takesThemeTint = true
        addSubview(surface)
        addSubview(content)
        if let closeButton {
            closeButton.alphaValue = 0
            addSubview(closeButton)
        }
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        surface.cornerRadius = Metrics.cardCornerRadius
        surface.frame = bounds
        content.frame = bounds
        if let closeButton {
            let side: CGFloat = 20
            let inset = Metrics.space2
            closeButton.frame = NSRect(x: bounds.width - side - inset, y: inset, width: side, height: side)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard closeButton != nil else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { closeButton?.animator().alphaValue = 1 }
    override func mouseExited(with event: NSEvent) { closeButton?.animator().alphaValue = 0 }
}

/// Interactive container for `Pinned` and `Earlier` native chat history hosts with working fold/unfold.
@MainActor
private final class PreviewChatHistoryContainer: NSView {
    private let pinned = SidebarChatHistoryHost(part: .pinned)
    private let earlier = SidebarChatHistoryHost(part: .earlier)
    private var state: SidebarChatHistoryState
    private let blockWidth: CGFloat

    init(initial: SidebarChatHistoryState, width: CGFloat) {
        self.state = initial
        self.blockWidth = width
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        wantsLayer = true
        for host in [pinned, earlier] {
            host.isHidden = false
            host.onToggleEarlier = { [weak self] in self?.toggleFold() }
            host.onShowMore = { [weak self] in self?.toggleLoading() }
            addSubview(host)
        }
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }

    private func toggleFold() {
        state.earlierFolded.toggle()
        rebuild()
    }

    private func toggleLoading() {
        state.loading.toggle()
        rebuild()
    }

    private func rebuild() {
        let m = SidebarLayoutMetrics.standard
        let pH = state.pinnedHeight(m)
        let eH = state.earlierHeight(m)
        let gap: CGFloat = pH > 0 && eH > 0 ? Metrics.space2 : 0
        pinned.isHidden = pH <= 0
        earlier.isHidden = eH <= 0
        pinned.frame = NSRect(x: 0, y: 0, width: blockWidth, height: pH)
        earlier.frame = NSRect(x: 0, y: pH + gap, width: blockWidth, height: eH)
        pinned.show(state, metrics: m, width: blockWidth)
        earlier.show(state, metrics: m, width: blockWidth)
        frame.size = NSSize(width: blockWidth, height: pH + gap + eH)
    }
}
