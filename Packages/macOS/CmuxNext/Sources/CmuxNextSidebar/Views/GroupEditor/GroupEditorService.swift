public import AppKit
public import CmuxNextDesign
import CmuxNextWakeups

/// Draws the sidebar's workspace group editor (`SidebarGroupEditorSurface`) natively in AppKit:
/// one reusable Liquid Glass panel (`GroupEditorPanel`) with `SidebarGroupEditorContentView`,
/// opening synchronously in a single frame with zero web views.
@MainActor
public final class GroupEditorService: SidebarGroupEditorSurface {
    /// How long the cached panel stays with no open before it is freed.
    public var idleLimit: Duration? = .seconds(10 * 60)

    /// One editor open.
    struct Open {
        let session: String
        var group: SidebarGroup
        let items: [[SidebarGroupEditorItem]]
        let anchor: PopupAnchor
        weak var parent: NSWindow?
        weak var themeAnchor: NSView?
        let events: SidebarGroupEditorEvents
        /// The name the person typed; nil while the field is untouched, so a name changed elsewhere
        /// meanwhile is never written back.
        var draft: String?
        /// The card is shown on screen.
        var shown = false

        /// The typed name to commit: trimmed, not empty and not the group's name now.
        var typedName: String? {
            guard let name = draft?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name != group.name else { return nil }
            return name
        }
    }

    private struct Warm {
        let panel: GroupEditorPanel
        let content: SidebarGroupEditorContentView
        let density: Density
        let pageScale: CGFloat
    }

    private var warm: Warm?
    private(set) var open: Open?
    private var height: CGFloat = 240
    private var sessions = 0
    private let idle = DemandTimer(owner: "GroupEditorService.idleRelease")
    /// When the panel was last shown (`debug.overlay_open_bench`).
    private(set) var lastReady: ContinuousClock.Instant?

    public init() {}

    /// The panel, for tests and `debug.popups`.
    var panel: NSPanel? { warm?.panel }
    /// The native content view, for tests.
    var contentView: SidebarGroupEditorContentView? { warm?.content }

    /// Whether the panel exists, so an open reuses it.
    public var isWarm: Bool { warm != nil }
    public var isPageReady: Bool { warm != nil }
    /// An editor is open and its card shows on screen (`debug.overlay_open_bench`).
    public var isCardShown: Bool { open?.shown == true && warm?.panel.isVisible == true }
    /// An editor is open.
    public var isOpen: Bool { open != nil }
    /// The open card shows for the open that started at `start`.
    public func drawn(since start: ContinuousClock.Instant) -> Bool { isCardShown && (lastReady.map { $0 >= start } ?? false) }
    /// Closes the open editor as a click outside does.
    public func cancelOpen() { dismiss() }

    /// Makes the reusable native panel ahead of the first open.
    public func prepare() {
        _ = warmed()
        if open == nil { scheduleRelease() }
    }

    /// Frees the panel while no editor is open; the next sign of intent or open makes it again.
    public func release() {
        idle.cancel()
        guard open == nil, let warm else { return }
        self.warm = nil
        warm.panel.onDismiss = nil
        warm.panel.parent?.removeChildWindow(warm.panel)
        warm.panel.orderOut(nil)
    }

    private func scheduleRelease() {
        guard let limit = idleLimit, warm != nil else { return }
        idle.schedule(after: limit) { @MainActor [weak self] in self?.release() }
    }

    private func warmed() -> Warm {
        if let warm, warm.density == Metrics.density, warm.pageScale == Typography.pageScale { return warm }
        if let stale = warm {
            stale.panel.onDismiss = nil
            stale.panel.parent?.removeChildWindow(stale.panel)
            stale.panel.orderOut(nil)
            self.warm = nil
        }
        let content = SidebarGroupEditorContentView(frame: NSRect(x: 0, y: 0, width: SidebarGroupEditor.width, height: height))
        let panel = GroupEditorPanel(content: content, width: SidebarGroupEditor.width)
        panel.onDismiss = { [weak self] in self?.dismiss() }
        content.onDraft = { [weak self] name in self?.recordDraft(name) }
        content.onColor = { [weak self] color in self?.pickColor(color) }
        content.onCustomColor = { [weak self] in self?.pickCustomColor() }
        content.onItem = { [weak self] id in self?.runItem(id) }
        content.onClose = { [weak self] in self?.dismiss() }
        let made = Warm(panel: panel, content: content, density: Metrics.density, pageScale: Typography.pageScale)
        warm = made
        return made
    }

    // MARK: SidebarGroupEditorSurface

    public func present(_ group: SidebarGroup, items: [[SidebarGroupEditorItem]], anchor: PopupAnchor, parent: NSWindow,
                        themeAnchor: NSView, ordersFront: Bool, events: SidebarGroupEditorEvents) {
        if open != nil { dismiss() }
        idle.cancel()
        let warm = warmed()
        sessions += 1
        let opened = Open(session: "group-editor-\(sessions)", group: group, items: items, anchor: anchor,
                          parent: parent, themeAnchor: themeAnchor, events: events)
        open = opened
        warm.panel.adoptThemeScope(of: themeAnchor)
        let palette = DesignSettings.shared.sidebarSections.groupPalette
        warm.content.configure(group: group, items: items, draft: nil, palette: palette)
        height = warm.content.fittingHeight(forWidth: SidebarGroupEditor.width)
        let targetFrame = frame(anchor: anchor, parent: parent)
        warm.panel.place(targetFrame)
        guard ordersFront else { return }
        open?.shown = true
        lastReady = .now
        warm.panel.reveal(over: parent)
        warm.content.focusNameField()
    }

    public func refresh(_ group: SidebarGroup) {
        guard var open else { return }
        open.group = group
        self.open = open
        let palette = DesignSettings.shared.sidebarSections.groupPalette
        warm?.content.refresh(group: group, hasDraft: open.draft != nil, palette: palette)
    }

    public func dismiss() {
        guard open != nil else { return }
        // Commit any active IME marked text through controlTextDidChange before reading open.typedName.
        warm?.panel.giveBackKeys()
        guard let open else { return }
        self.open = nil
        if let name = open.typedName { open.events.rename(name) }
        if let panel = warm?.panel {
            if open.shown {
                panel.close(toward: open.anchor.rect)
            } else {
                panel.veil()
            }
        }
        open.events.close()
        scheduleRelease()
    }

    // MARK: Interactions

    func recordDraft(_ name: String) {
        guard var open else { return }
        open.draft = name
        self.open = open
    }

    func pickColor(_ color: GroupColor) {
        guard let open else { return }
        open.events.color(color)
    }

    func pickCustomColor() {
        guard let open else { return }
        open.events.customColor()
        dismiss()
    }

    func runItem(_ id: String) {
        guard var open else { return }
        if let name = open.typedName {
            open.events.rename(name)
            open.draft = nil
            self.open = open
        }
        open.events.item(id)
        dismiss()
    }

    /// The panel's frame (with its shadow band) for the card at its measured height.
    func frame(anchor: PopupAnchor, parent: NSWindow) -> NSRect {
        PopupStyle.standard.windowFrame(forCard: SidebarGroupEditor.cardFrame(anchor: anchor, parent: parent, height: height))
    }
}

/// The group editor's Liquid Glass panel, a child of the sidebar's window. It takes the keys only
/// while the app is active (`ActiveAppKeyPanel`).
@MainActor
final class GroupEditorPanel: ActiveAppKeyPanel, FullScreenFollowingChild {
    /// Closes the editor: the panel lost the keys, or Escape.
    var onDismiss: (() -> Void)?
    private let card: NSView
    private var generation = 0

    init(content: NSView, width: CGFloat) {
        let size = NSSize(width: width, height: 240)
        card = Glass.makeMenuPanel(content: content)
        super.init(contentRect: PopupStyle.standard.windowFrame(forCard: NSRect(origin: .zero, size: size)),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        hidesOnDeactivate = true
        collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        card.frame = NSRect(origin: .zero, size: size)
        adoptPopupStyle(card: card)
        setAccessibilityLabel(GroupEditorStrings.editor)
        onKeyElsewhere = { [weak self] in self?.onDismiss?() }
    }

    override var canBecomeMain: Bool { false }

    /// The card is hidden between opens.
    var isVeiled: Bool { card.alphaValue == 0 }
    /// The popup's shadow shows; a hidden card casts none.
    var castsShadow: Bool { !((contentView as? PopupHostView)?.shadowLayer.isHidden ?? true) }

    private func showShadow(_ shown: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        (contentView as? PopupHostView)?.shadowLayer.isHidden = !shown
        CATransaction.commit()
    }

    func place(_ frame: NSRect) {
        guard frame != self.frame else { return }
        setFrame(frame, display: true)
    }

    /// Shows the card over `parent` in one step (no fade or grow in) and takes the keys.
    func reveal(over parent: NSWindow) {
        generation += 1
        attach(to: parent)
        showPopupAtOnce()
        card.alphaValue = 1
        showShadow(true)
        ignoresMouseEvents = false
        makeKey()
    }

    /// Fades the card out toward `anchor` (screen coordinates) like every popup, then orders out.
    func close(toward anchor: CGRect) {
        generation += 1
        let closing = generation
        ignoresMouseEvents = true
        giveBackKeys()
        closePopup(pivot: popupPivot(toward: anchor)) { [weak self] in
            guard let self, self.generation == closing else { return }
            self.veil()
            self.parent?.removeChildWindow(self)
            self.orderOut(nil)
        }
    }

    func giveBackKeys() {
        makeFirstResponder(nil)
        if isKeyWindow, let parent, parent.isVisible { parent.makeKey() }
    }

    func veil() {
        generation += 1
        card.alphaValue = 0
        showShadow(false)
        resetPopupScale()
        alphaValue = 1
        ignoresMouseEvents = true
    }

    private func attach(to parent: NSWindow) {
        if self.parent !== parent {
            self.parent?.removeChildWindow(self)
            parent.addChildWindow(self, ordered: .above)
        }
        if !isVisible { orderFront(nil) }
    }

    override func resignKey() {
        super.resignKey()
        onDismiss?()
    }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }
}
