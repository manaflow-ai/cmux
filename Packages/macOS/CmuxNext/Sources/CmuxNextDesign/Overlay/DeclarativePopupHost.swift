import AppKit
import CmuxNextCompat

/// A generated popup model rendered by AppKit, including editable fields and native child menus.
@MainActor
final class DeclarativePopupHost {
    private weak var webView: NSView?
    private let zoom: () -> CGFloat
    private let send: ([String: Any]) -> Void
    private let isAppActive: () -> Bool
    private let panel = NativePopupPanel(identifier: "cmux.page-popup.native")
    private let content = NativePopupContent()
    private let popup: NativePopupHost
    private let surface: OverlaySurfaceView
    private var model: NativePopupModel?
    private var child: DeclarativePopupHost?
    private var childRowID: String?
    private var shownAnchor: CGRect?
    private weak var shownParent: NSWindow?
    private weak var parent: DeclarativePopupHost?
    private weak var returnResponder: NSResponder?
    private weak var returnWindow: NSWindow?
    private var sideBySide = false
    private var retired: [String: Int] = [:]
    private var editSequence = 0
    private var pendingEdits = NativePopupInputState()
    private var presentationGeneration = 0
    private var openingGeneration = 0

    init(webView: NSView, zoom: @escaping () -> CGFloat, send: @escaping ([String: Any]) -> Void,
         isAppActive: @escaping () -> Bool = { NSApp?.isActive ?? false }) {
        self.webView = webView
        self.zoom = zoom
        self.send = send
        self.isAppActive = isAppActive
        panel.isAppActive = isAppActive
        popup = NativePopupHost(panel: panel)
        popup.followsOpeningPress = true
        let scroll = OverlayScrollView()
        // Scrolls and resizes reach the content, which draws only the rows in view.
        scroll.contentView = PopupClipView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        SystemScrollers.follow(scroll)
        content.autoresizingMask = [.width]
        scroll.documentView = content
        surface = Glass.makeMenuPanel(content: scroll)
        surface.samplesBehindWindow = true
        panel.adoptPopupStyle(card: surface)
        popup.onDismiss = { [weak self] in
            guard let self else { return }
            // A submenu's own dismissal closes only that layer; the root keeps its own
            // outside-click, deactivation and key-loss rules and closes everything itself.
            if popup.dismissalReason == "escape" || parent != nil { dismiss(reason: popup.dismissalReason) }
            else { root.dismiss(reason: popup.dismissalReason) }
        }
        // A child assigns its model before taking the keys. Preserve the ancestor through
        // that synchronous key transfer, while outside-click and deactivation rules stay live.
        popup.keepsOpenOnKeyLoss = { [weak self] in self?.child?.activeID != nil }
        // The root stays open for a press in any of its layers. A submenu stays open only for a
        // press in itself or its own submenus: a press back in an ancestor panel closes it.
        popup.keepsOpen = { [weak self] event in
            guard let self, let window = event.window else { return false }
            return (parent == nil ? root : self).contains(window) && window.containsPopupCardClick(event)
        }
        // NativePopupHost installs key-loss handling and the click/escape monitors. Keep that
        // callback intact: replacing it here would skip the host's focus restoration path.
        content.emit = { [weak self] type, id, value in self?.event(type, id: id, value: value, reason: self?.content.selectionReason) }
        content.openSubmenu = { [weak self] row, view in self?.open(row, from: view) }
        content.dismiss = { [weak self] in self?.dismiss(reason: "escape") }
        content.commit = { [weak self] in
            guard let self, model != nil, popup.isShown else { return }
            root.dismiss(reason: "commit")
        }
        content.allocateEditSequence = { [weak self] floor in
            guard let owner = self?.root else { return floor + 1 }
            owner.editSequence = max(owner.editSequence, floor) + 1
            return owner.editSequence
        }
    }

    var shownFrame: CGRect? { popup.isShown && model != nil ? popup.cardFrame : nil }
    var activeID: String? { model?.id }

    private var root: DeclarativePopupHost { parent?.root ?? self }

    private func contains(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window === panel || child?.contains(window) == true
    }

    func show(_ incoming: NativePopupModel, screenAnchor: CGRect? = nil, in parentWindow: NSWindow? = nil,
              sideBySide: Bool = false, preserveKey: Bool = false) -> [String: Any] {
        var next = incoming
        guard next.isValid, let webView, let window = parentWindow ?? webView.window, window.isVisible else { return ["shown": false] }
        self.sideBySide = sideBySide
        guard next.revision > (retired[next.id] ?? -1) else { return ["shown": false] }
        if let current = model, current.id == next.id, next.revision < current.revision { return ["shown": false] }
        let opening = !popup.isShown || model?.id != next.id
        presentationGeneration += 1
        let generation = presentationGeneration
        if let current = model, current.id != next.id {
            retire(current.id, revision: current.revision)
            model = nil
            content.invalidatePresentation()
            child?.hide()
            child = nil
            deliver(NativePopupEvent(type: .dismiss, popupId: current.id, revision: current.revision, reason: "replaced"))
            guard presentationGeneration == generation else { return ["shown": false] }
        }
        if opening {
            openingGeneration += 1
            if parent == nil { editSequence = 0; pendingEdits = NativePopupInputState() }
            content.beginPresentation()
            child?.hide()
            child = nil
            returnWindow = window
            returnResponder = window.firstResponder
        }
        if parent == nil { next = pendingEdits.preservingLocalEdits(in: next) }
        model = next
        content.setFrameSize(NSSize(width: next.width * zoom(), height: content.frame.height))
        content.update(next)
        let scale = zoom()
        let local = CGRect(x: next.anchor.left * scale, y: next.anchor.top * scale,
                           width: (next.anchor.right - next.anchor.left) * scale,
                           height: (next.anchor.bottom - next.anchor.top) * scale)
        let flipped = webView.isFlipped ? local : CGRect(x: local.minX, y: webView.bounds.height - local.maxY,
                                                        width: local.width, height: local.height)
        let anchor = screenAnchor ?? window.convertToScreen(webView.convert(flipped, to: nil))
        shownAnchor = anchor
        shownParent = window
        panel.adoptThemeScope(of: webView)
        surface.applyTheme()
        let styleV2 = DesignSettings.shared.experiment("menuStyleV2")
        applyEdge(styleV2: styleV2)
        // `experiments.menuStyleV2`: a submenu sits flush on its parent row, its first row level with
        // that row (the card rises by the first row's inset: padding, plus the title when it has one).
        var placedAnchor = anchor
        if sideBySide, styleV2, let firstRow = content.rowViews.first?.1.frame.minY { placedAnchor.origin.y += firstRow }
        popup.dismissalWindow = webView.window
        guard let placed = popup.show(size: NSSize(width: next.width * scale, height: content.contentHeight),
                                      anchor: placedAnchor, in: window, preferred: next.side == .top ? .above : .below,
                                      trailing: sideBySide ? false : next.align == .end, makeKey: opening,
                                      sideBySide: sideBySide, sideGap: styleV2 ? 0 : 4) else { model = nil; return ["shown": false] }
        content.setFrameSize(NSSize(width: content.superview?.bounds.width ?? placed.frame.width,
                                   height: content.contentHeight))
        content.layoutSubtreeIfNeeded()
        if opening { content.focusInitial() }
        else if preserveKey { FocusRoute(.system, "a popup keeps its keys").makeKey(panel) }
        return ["shown": true, "popupId": next.id, "revision": next.revision,
                "frame": [placed.frame.minX, placed.frame.minY, placed.frame.width, placed.frame.height]]
    }

    func update(_ next: NativePopupModel, screenAnchor: CGRect? = nil, preserveKey: Bool = false) {
        guard let current = model, current.id == next.id, next.revision > current.revision, popup.isShown else { return }
        let childWasKey = child?.panel.isKeyWindow == true
        _ = show(next, screenAnchor: screenAnchor ?? (parent == nil ? nil : shownAnchor), in: shownParent,
                 sideBySide: sideBySide, preserveKey: preserveKey)
        guard let next = model else { return }
        if let child, let childRowID,
           let submenu = Self.submenu(of: next, root: nil, rowID: childRowID),
           let view = content.rowView(id: childRowID) {
            child.update(submenu, screenAnchor: submenuAnchor(for: view), preserveKey: childWasKey)
        } else {
            child?.hide()
            child = nil
            childRowID = nil
        }
    }

    func hide(id: String? = nil, revision: Int? = nil) {
        if let id, let revision {
            guard id == model?.id, revision == model?.revision else { return }
            // Only the currently displayed identity may create a tombstone. A stale hide
            // for an already replaced or dismissed revision must not block a later show.
            retire(id, revision: revision)
        } else if id != nil { return }
        presentationGeneration += 1
        content.invalidatePresentation()
        if let model { retire(model.id, revision: model.revision) }
        child?.hide()
        child = nil
        model = nil
        popup.hide()
        if let window = returnWindow, window.isVisible, let responder = returnResponder {
            FocusRoute(.system, "a popup hides: the keys go back").moveKeyboard(in: window, to: responder)
        }
    }

    private func retire(_ id: String, revision: Int) {
        retired[id] = max(retired[id] ?? -1, revision)
        // The native page owns bounded recent tombstones, not the lifetime of every React mount.
        if retired.count > 256, let oldest = retired.keys.first(where: { $0 != id && $0 != model?.id }) { retired.removeValue(forKey: oldest) }
    }

    func dismiss(reason: String) {
        guard let model else { hide(); return }
        // Children share the root's action identity, but closing one is a local navigation
        // operation. Only the root may dismiss the consumer's React popup state.
        if parent != nil { hide(); return }
        let event = NativePopupEvent(type: .dismiss, popupId: model.id, revision: model.revision, reason: reason)
        hide()
        deliver(event)
    }

    /// The gate (which events reach the page, which edits the root keeps, whether a pick
    /// closes) is cmux-design-core's `popup.event`.
    private func event(_ type: NativePopupEventType, id: String?, value: String?, reason: String? = nil) {
        guard let model, popup.isShown, let current = root.model else { return }
        let request = EventRequest(model: model, root: current, type: type, id: id, value: value, reason: reason,
                                   lastEditSequence: content.lastEditSequence,
                                   emittingRevision: content.emittingRevision ?? content.model?.revision)
        let outcome = DesignCore.value("popup.event", request, as: EventOutcome.self,
                                       else: EventOutcome(event: nil, recordsEdit: false, dismisses: false))
        guard let event = outcome.event else { return }
        let opening = root.openingGeneration
        if outcome.recordsEdit, let editSequence = event.editSequence, let id, let value {
            root.pendingEdits.record(id: id, value: value, model: current, allocate: { _ in editSequence })
            root.model = root.pendingEdits.preservingLocalEdits(in: current)
        }
        deliver(event)
        if outcome.dismisses, root.model?.id == current.id, root.openingGeneration == opening {
            root.dismiss(reason: "pick")
        }
    }

    private func deliver(_ event: NativePopupEvent) {
        var object: [String: Any] = ["type": event.type.rawValue, "popupId": event.popupId, "revision": event.revision]
        if let id = event.id { object["id"] = id }
        if let value = event.value { object["value"] = value }
        if let reason = event.reason { object["reason"] = reason }
        if let editSequence = event.editSequence { object["editSequence"] = editSequence }
        send(object)
    }

    private func open(_ row: NativePopupRow, from view: NSView) {
        guard let model, let current = root.model, let webView,
              let next = Self.submenu(of: model, root: current, rowID: row.id) else { return }
        child?.hide()
        let submenu = DeclarativePopupHost(webView: webView, zoom: zoom, send: send, isAppActive: isAppActive)
        submenu.parent = self
        child = submenu
        childRowID = row.id
        _ = submenu.show(next, screenAnchor: submenuAnchor(for: view), in: panel, sideBySide: true)
    }

    /// `experiments.menuStyleV2` in dark mode: a 1 pt hairline in the separator ink edges the card in
    /// place of the popup shadow; light mode (and the switch off) keeps the shadow and no line.
    private func applyEdge(styleV2: Bool) {
        let hairline = styleV2 && surface.themeTokens.isDark
        (panel.contentView as? PopupHostView)?.shadowLayer.isHidden = hairline
        surface.contentView.wantsLayer = true
        guard let layer = surface.contentView.layer else { return }
        layer.borderWidth = hairline ? Metrics.lineWidth(1) : 0
        layer.borderColor = hairline ? surface.performWithTheme { Palette.separator.cgColor } : nil
    }

    private func submenuAnchor(for view: NSView) -> CGRect {
        let rowFrame = panel.convertToScreen(view.convert(view.bounds, to: nil))
        let card = popup.cardFrame
        return CGRect(x: card.minX, y: rowFrame.minY, width: card.width, height: rowFrame.height)
    }

    /// The model a submenu opens with: `rowID`'s children under the parent's identity, with no
    /// rail, footer, columns, search or highlight, titled with the row's label and aligned to start
    /// (its side-by-side placement owns the horizontal side, so the root's trailing alignment cannot
    /// pull it back over its parent row). Nil when the row is not an enabled row of `root` (else
    /// `model`) that opens children. cmux-design-core's `popup.submenu`.
    private static func submenu(of model: NativePopupModel, root: NativePopupModel?, rowID: String) -> NativePopupModel? {
        DesignCore.value("popup.submenu", SubmenuRequest(model: model, root: root, rowId: rowID),
                         as: SubmenuReply.self, else: SubmenuReply(model: nil)).model
    }
}

private struct EventRequest: Encodable {
    let model: NativePopupModel
    let root: NativePopupModel?
    let type: NativePopupEventType
    let id: String?
    let value: String?
    let reason: String?
    let lastEditSequence: Int?
    let emittingRevision: Int?
}

private struct EventOutcome: Decodable {
    let event: NativePopupEvent?
    let recordsEdit: Bool
    let dismisses: Bool
}

private struct SubmenuRequest: Encodable {
    let model: NativePopupModel
    let root: NativePopupModel?
    let rowId: String
}

private struct SubmenuReply: Decodable {
    let model: NativePopupModel?
}
