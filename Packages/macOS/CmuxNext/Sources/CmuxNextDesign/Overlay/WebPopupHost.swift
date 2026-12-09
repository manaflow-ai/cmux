public import AppKit

/// A page's menu drawn past its window's edge (cx-6k6cg). A page menu that has no room above or
/// below its anchor inside the web view hands its rows here: they show in a child panel of the
/// window (``ContentChildPanel``, the ``Glass/makeOverlayPanel`` surface) on the screen, below the
/// anchor or above it (``PopupPlacement``), as a Mac menu does. The page keeps its own menu,
/// invisible, so the keyboard, focus and accessibility stay its own: arrows move its highlight and
/// it sends ``update(_:)``; a click or hover here goes back as an event (`pick`, `highlight`), and
/// a click outside the page or the app going inactive as `dismiss`. Placement, motion and the
/// dismiss rules are the shared ``NativePopupHost``'s.
@MainActor
public final class WebPopupHost {
    /// One row of the page's menu.
    public struct Item: Equatable, Sendable {
        public var id: String
        public var label: String
        public var shortcut: String?
        public var checked: Bool
        public var disabled: Bool
        public var separator: Bool
    }

    /// What the page sends: its rows, the highlighted one, the anchor (CSS px in the page's
    /// viewport), the side it prefers and the menu's width (CSS px).
    public struct Model: Equatable, Sendable {
        /// The generated native-first model; nil only for an unmigrated overflow consumer.
        public var declaration: NativePopupModel?
        public var items: [Item]
        public var highlighted: String?
        public var anchor: CGRect
        public var side: PopupPlacement.Side
        public var trailing: Bool
        public var width: CGFloat
        /// A tooltip: its one row's text and shortcut show on the app's one tooltip (``TooltipPresenter``).
        public var tooltip: Bool
        /// The page asks for no entrance (`popupHost.ts` sets it on every menu, and on tooltips on
        /// the New Tab). Menus and tooltips open in one frame whatever it says; a menu's close still fades.
        public var instant: Bool

        /// Reads `{items:[{id,label,shortcut?,checked?,disabled?,separator?}], highlighted?,
        /// anchor:{left,top,right,bottom}, side:"bottom"|"top", align:"start"|"end", width,
        /// kind?:"menu"|"tooltip", instant?:true}`.
        public init?(_ params: [String: Any]) {
            if params["schemaVersion"] != nil {
                guard let declaration = NativePopupModel.decode(params) else { return nil }
                self.declaration = declaration
                items = []
                highlighted = nil
                anchor = .zero
                side = .below
                trailing = false
                width = declaration.width
                tooltip = false
                instant = true
                return
            }
            declaration = nil
            guard let rows = params["items"] as? [[String: Any]], let anchor = params["anchor"] as? [String: Any],
                  let left = Self.number(anchor["left"]), let top = Self.number(anchor["top"]),
                  let right = Self.number(anchor["right"]), let bottom = Self.number(anchor["bottom"]) else { return nil }
            items = rows.prefix(200).compactMap { row in
                guard let id = row["id"] as? String, id.count <= 64 else { return nil }
                return Item(id: id, label: String((row["label"] as? String ?? "").prefix(300)),
                            shortcut: (row["shortcut"] as? String).map { String($0.prefix(40)) },
                            checked: row["checked"] as? Bool ?? false, disabled: row["disabled"] as? Bool ?? false,
                            separator: row["separator"] as? Bool ?? false)
            }
            highlighted = (params["highlighted"] as? String).flatMap { $0.count <= 64 ? $0 : nil }
            self.anchor = CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
            side = params["side"] as? String == "top" ? .above : .below
            trailing = params["align"] as? String == "end"
            tooltip = params["kind"] as? String == "tooltip"
            instant = params["instant"] as? Bool ?? false
            width = max(tooltip ? 40 : 120, min(Self.number(params["width"]) ?? 200, 800))
        }

        private static func number(_ value: Any?) -> CGFloat? {
            // A frame from NaN or infinity would throw in AppKit.
            (value as? NSNumber).map { CGFloat(truncating: $0) }.flatMap { $0.isFinite ? $0 : nil }
        }
    }

    /// The page's web view, its zoom (CSS px to points) and where events go to the page.
    private weak var webView: NSView?
    private let zoom: () -> CGFloat
    private let send: ([String: Any]) -> Void
    private var popup: NativePopupHost?
    private var panel: WebPopupPanel? { popup?.panel as? WebPopupPanel }
    private var model: Model?
    private var declarationHost: DeclarativePopupHost?
    private var presentationGeneration = 0
    private var declarationShowDepth = 0

    public init(webView: NSView, zoom: @escaping () -> CGFloat, send: @escaping ([String: Any]) -> Void) {
        self.webView = webView
        self.zoom = zoom
        self.send = send
    }

    /// The frame the menu is showing at (screen), for tests and `debug.window_list`.
    public var shownFrame: CGRect? {
        if model?.tooltip == true {
            let presenter = TooltipPresenter.shared
            guard presenter.external != nil, presenter.panel.isVisible else { return nil }
            return presenter.panel.frame.insetBy(dx: TooltipPanel.margin, dy: TooltipPanel.margin)
        }
        return declarationHost?.shownFrame ?? (popup?.isShown == true && model != nil ? popup?.cardFrame : nil)
    }

    /// Shows the page's menu on the screen; the reply names the side it took and its frame.
    @discardableResult
    public func show(_ model: Model) -> [String: Any] {
        if model.declaration == nil, declarationShowDepth != 0 || declarationHost?.activeID != nil { return ["shown": false] }
        presentationGeneration += 1
        let generation = presentationGeneration
        if let declaration = model.declaration {
            declarationShowDepth += 1
            defer { declarationShowDepth -= 1 }
            guard let webView else { return ["shown": false] }
            let replacing = self.model != nil
            self.model = nil
            popup?.hide()
            if replacing {
                send(["type": "dismiss"])
                guard presentationGeneration == generation else { return ["shown": false] }
            }
            let host = declarationHost ?? DeclarativePopupHost(webView: webView, zoom: zoom, send: send)
            declarationHost = host
            return host.show(declaration)
        }
        // An old overflow effect cannot displace an active declarative native popup.
        guard let webView, let window = webView.window, window.isVisible else { return ["shown": false] }
        if model.tooltip { return showTooltip(model, in: webView, window: window) }
        if self.model?.tooltip == true { TooltipPresenter.shared.hideExternal() }
        self.model = model
        let popup = self.popup ?? makePopup()
        self.popup = popup
        guard let panel = popup.panel as? WebPopupPanel else { return ["shown": false] }
        panel.ignoresMouseEvents = model.tooltip
        panel.rows.update(model.items, highlighted: model.highlighted)
        let scale = zoom()
        let local = CGRect(x: model.anchor.minX * scale, y: model.anchor.minY * scale,
                           width: model.anchor.width * scale, height: model.anchor.height * scale)
        let flipped = webView.isFlipped ? local : CGRect(x: local.minX, y: webView.bounds.height - local.maxY,
                                                         width: local.width, height: local.height)
        let anchor = window.convertToScreen(webView.convert(flipped, to: nil))
        let size = CGSize(width: model.width * scale, height: panel.rows.contentHeight)
        guard let placed = popup.show(size: size, anchor: anchor, in: window, preferred: model.side,
                                      trailing: model.trailing) else { return ["shown": false] }
        panel.isClosing = false
        let frame = placed.frame
        return ["shown": true, "side": placed.side == .below ? "bottom" : "top",
                "frame": [frame.minX, frame.minY, frame.width, frame.height]]
    }

    /// A page's tooltip past its window's edge is the app's one tooltip (``TooltipPresenter``): the same
    /// panel, text and keycap as a view's, never a menu row (Lawrence 2026-11-20: one tooltip, everywhere).
    private func showTooltip(_ model: Model, in webView: NSView, window: NSWindow) -> [String: Any] {
        popup?.hide()
        self.model = model
        let item = model.items.first { !$0.separator }
        let scale = zoom()
        let local = CGRect(x: model.anchor.minX * scale, y: model.anchor.minY * scale,
                           width: model.anchor.width * scale, height: model.anchor.height * scale)
        let flipped = webView.isFlipped ? local : CGRect(x: local.minX, y: webView.bounds.height - local.maxY,
                                                         width: local.width, height: local.height)
        let anchor = window.convertToScreen(webView.convert(flipped, to: nil))
        guard let item, let placed = TooltipPresenter.shared.showExternal(text: item.label, shortcut: item.shortcut, anchor: anchor,
                                                                          preferAbove: model.side == .above, in: webView) else {
            self.model = nil
            return ["shown": false]
        }
        let frame = placed.frame
        return ["shown": true, "side": placed.below ? "bottom" : "top",
                "frame": [frame.minX, frame.minY, frame.width, frame.height]]
    }

    private func makePopup() -> NativePopupHost {
        let popup = NativePopupHost(panel: WebPopupPanel(onPick: { [weak self] id in self?.picked(id) },
                                                         onHover: { [weak self] id in self?.send(["type": "highlight", "id": id]) }))
        popup.followsOpeningPress = true
        // The page closes its own menu on a click in it.
        popup.keepsOpen = { [weak self] event in
            guard let webView = self?.webView, event.window === webView.window else { return false }
            return webView.bounds.contains(webView.convert(event.locationInWindow, from: nil))
        }
        popup.onDismiss = { [weak self] in
            guard let self, model != nil else { return }
            model = nil
            panel?.isClosing = true
            send(["type": "dismiss"])
        }
        return popup
    }

    /// New rows or a new highlight (the page's arrows, its filter); the place stays.
    public func update(_ model: Model) {
        if let declaration = model.declaration {
            declarationHost?.update(declaration)
            return
        }
        // A tooltip's new text or place shows again; it never has a highlight.
        if model.tooltip || self.model?.tooltip == true {
            guard self.model != nil, model != self.model else { return }
            show(model)
            return
        }
        // A menu closing here stays closed: the page may still post an update for it.
        guard self.model != nil, panel?.isVisible == true else { return }
        if model.items != self.model?.items || model.anchor != self.model?.anchor ||
            model.tooltip != self.model?.tooltip || model.width != self.model?.width ||
            model.side != self.model?.side || model.trailing != self.model?.trailing ||
            model.instant != self.model?.instant { show(model); return }
        self.model = model
        panel?.rows.update(model.items, highlighted: model.highlighted)
    }

    public func hide() {
        presentationGeneration += 1
        declarationHost?.hide()
        if model?.tooltip == true { TooltipPresenter.shared.hideExternal() }
        model = nil
        panel?.isClosing = true
        popup?.hide()
    }

    private func picked(_ id: String) {
        guard model?.items.contains(where: { $0.id == id && !$0.disabled && !$0.separator }) == true else { return }
        // Capture the release modifiers before retiring the menu; the callback may open another.
        let modifiers = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        hide()
        send(["type": "pick", "id": id, "altKey": modifiers.contains(.option),
              "ctrlKey": modifiers.contains(.control), "metaKey": modifiers.contains(.command),
              "shiftKey": modifiers.contains(.shift)])
    }

    /// Ends the menu from this side (its tab hid or closed): the page closes its own as well.
    public func dismiss() {
        presentationGeneration += 1
        if model != nil {
            hide()
            send(["type": "dismiss"])
        } else {
            declarationHost?.dismiss(reason: "owner-hidden")
        }
    }

    /// Wire hide is owner-bound; a stale page effect cannot hide a newer popup.
    public func hideRequest(_ params: [String: Any]) {
        if params["schemaVersion"] != nil {
            guard let id = params["id"] as? String, let revision = params["revision"] as? Int else { return }
            declarationHost?.hide(id: id, revision: revision)
        } else if declarationShowDepth == 0, declarationHost?.activeID == nil {
            hide()
        }
    }
}

/// The child panel a page's menu shows in past the window's edge (`debug.window_list` kind
/// `page-popup`).
public final class WebPopupPanel: ContentChildPanel, PointerPassThroughWindow {
    let rows: WebPopupRows
    /// The rows it shows and the height they take (`debug.page_popup`): a frame shorter than
    /// that scrolls.
    public var rowCount: Int { rows.itemCount }
    public var contentHeight: CGFloat { rows.contentHeight }
    /// Fading out after a hide: gone for the page and for `debug.page_popup`.
    public internal(set) var isClosing = false
    private let shadowBandForwarder = PopupShadowBandForwarder()

    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    public override func sendEvent(_ event: NSEvent) {
        if shadowBandForwarder.forwardIfInShadowBand(event, from: self) { return }
        super.sendEvent(event)
    }

    public func passesPointer(atScreen point: CGPoint) -> Bool {
        !popupCardFrame.contains(point)
    }

    init(onPick: @escaping (String) -> Void, onHover: @escaping (String) -> Void) {
        rows = WebPopupRows(onPick: onPick, onHover: onHover)
        super.init()
        identifier = NSUserInterfaceItemIdentifier("cmux.page-popup")
        setAccessibilityElement(false)
        // Rows the screen cannot fit scroll, as a Mac menu's do.
        let scroll = OverlayScrollView()
        // Scrolls and resizes reach the rows, which draw only the ones in view.
        scroll.contentView = PopupClipView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        SystemScrollers.follow(scroll)
        scroll.documentView = rows
        let surface = Glass.makeMenuPanel(content: scroll)
        surface.samplesBehindWindow = true
        // The one popup shadow (POLISH: subtle shadows, one elevation), like the page's own menus;
        // the window's shadow was the system's, heavier.
        adoptPopupStyle(card: surface)
    }

    /// The menu's card (screen), without the shadow band around it.
    public var cardFrame: CGRect { PopupStyle.standard.cardFrame(inWindow: frame) }
}
