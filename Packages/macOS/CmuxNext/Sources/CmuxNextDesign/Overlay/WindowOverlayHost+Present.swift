public import AppKit

public extension WindowOverlayHost {
    /// Shows `content` above every page of the window. `content` keeps its
    /// frame size (its fitting size when it has none); the kind and anchor
    /// decide where it goes.
    func present(_ content: NSView, options: OverlayOptions) -> OverlayHandle {
        let handle = OverlayHandle(id: nextID, content: content, options: options, host: self)
        nextID += 1
        // The window closed (a late caller got its torn-down host): nothing shows, and no view,
        // observer, modal state or Escape monitor is installed for a window that is gone. The
        // handle ends on the next main-actor turn, after the caller wired its `onDismiss`, so the
        // caller's own cleanup runs as it does for an overlay whose window closes.
        if isTearingDown {
            handle.host = nil
            Task { @MainActor in handle.dismiss() }
            return handle
        }
        if content.frame.size == .zero { content.setFrameSize(content.fittingSize) }
        let container = panel.container(for: options.effectiveLayer)
        var scrim: OverlayScrimView?
        if options.dimsContent, !isAppHost {
            let view = OverlayScrimView(frame: container.bounds)
            view.identifier = NSUserInterfaceItemIdentifier("overlay-scrim-\(handle.id)")
            container.addSubview(view)
            scrim = view
        }
        let contentID = ObjectIdentifier(content), closing = OverlayFadeHelper.isClosing(content, active: activeFadeID)
        let resumeOpacity = closing ? content.layer.flatMap { (Motion.presentationValue($0, "opacity") as? NSNumber)?.floatValue } : nil
        activeFadeID.removeValue(forKey: contentID); content.removeFromSuperview()
        // Presented again while its close was fading out. A content that keeps its own alpha keeps it
        // here, before `syncPanel()` orders the panel in and commits a frame: set back by the caller
        // after this call, it showed one frame at full opacity first.
        if !options.keepsContentAlpha { content.alphaValue = 1 }
        if case .pane(let clip) = options.effectiveLayer, !isAppHost {
            let clipView = OverlayClipView(frame: clip)
            clipView.addSubview(content)
            container.addSubview(clipView)
            handle.clipView = clipView
        } else {
            container.addSubview(content)
        }
        handles.append(handle)
        // After the new overlay is listed: a stale fade of this same content leaves it where it is (review of #42346).
        endStaleFades()
        cachedRegions = nil
        // A content that grows or shrinks on its own (a SwiftUI popover) changes the regions.
        handle.contentPostedFrameChanges = content.postsFrameChangedNotifications
        content.postsFrameChangedNotifications = true
        handle.frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: content, queue: .main
        ) { [weak self] _ in
            // main-proof: observer on queue: .main
            MainActor.assumeIsolated {
                self?.cachedRegions = nil
                self?.updateMouseRouting()
            }
        }
        // Before the panel attaches: ordering it in displays and commits its layers at once, and the
        // window server showed one frame of the whole dialog and scrim before the fade began
        // (debug.dialog_strip: half the opens, the base build too).
        if options.kind == .dialog { hideForEntrance([scrim, content].compactMap(\.self), keeping: closing ? content : nil, at: resumeOpacity) }
        syncPanel()
        layout(handle)
        if options.kind == .dialog {
            if options.holdsEntrance { handle.heldEntrance = (scrim, true, closing, resumeOpacity) } else { animateIn(content, scrim: scrim, closing: closing, fromOpacity: resumeOpacity) }
        }
        if options.isModal { beginModal(handle) }
        updateMouseRouting()
        updateEscapeMonitor()
        onBlockingChange?()
        return handle
    }

    private func hideForEntrance(_ views: [NSView], keeping content: NSView? = nil, at opacity: Float? = nil) {
        OverlayFadeHelper.hideForEntrance(views, keeping: content, at: opacity, active: activeFadeID)
    }

    /// A dialog arrives (POLISH: no flash, no cut): its card fades in and grows from
    /// `Motion.panelOpenScale` about its center on the `appear` spring, as the palette opens, while
    /// the scrim eases in on the `scrim` token, the one every whole-window wash uses (the
    /// inactive-window tint that follows the dialog taking key included), so the window darkens in
    /// one even step instead of a quick dim and then a slow one. Under Reduce Motion only the fades
    /// remain; with animation off it shows in one frame. Presented again while its close still runs,
    /// it continues from what is on screen.
    func animateIn(_ content: NSView, scrim: NSView?) {
        animateIn(content, scrim: scrim, closing: OverlayFadeHelper.isClosing(content, active: activeFadeID), fromOpacity: nil)
    }

    internal func animateIn(_ content: NSView, scrim: NSView?, closing: Bool, fromOpacity: Float?) {
        OverlayFadeHelper.animateIn(content, scrim: scrim, closing: closing, fromOpacity: fromOpacity)
    }

    /// 0 for `.pane`, 1 for `.window`, 2 for `.modal` (bottom to top).
    func layerIndex(of handle: OverlayHandle) -> Int {
        switch handle.options.effectiveLayer {
        case .pane: 0
        case .window: 1
        case .modal: 2
        }
    }

    /// The overlay's frame in window coordinates.
    func frameInWindow(_ handle: OverlayHandle) -> NSRect {
        guard let clip = handle.clipView else { return handle.content.frame }
        return handle.content.frame.offsetBy(dx: clip.frame.minX, dy: clip.frame.minY)
    }

    /// ``OverlayOptions/mouseRect`` in window coordinates, at the content's frame as placed.
    func mouseRect(of handle: OverlayHandle) -> NSRect? {
        guard let rect = handle.options.mouseRect else { return nil }
        let frame = frameInWindow(handle)
        let y = handle.content.isFlipped ? frame.maxY - rect.maxY : frame.minY + rect.minY
        return NSRect(x: frame.minX + rect.minX, y: y, width: rect.width, height: rect.height)
    }

    /// Where the overlay takes clicks (window coordinates), nil for its whole frame: a dialog's
    /// card (``OverlayOptions/mouseRect``).
    func clickRegions(of handle: OverlayHandle) -> [NSRect]? {
        mouseRect(of: handle).map { [$0] }
    }

    /// What of the overlay shows (window coordinates): a `.pane` overlay
    /// inside its clip and outside every occluder.
    func visibleRegion(of handle: OverlayHandle) -> [NSRect] {
        let frame = frameInWindow(handle)
        guard case .pane(let clip) = handle.options.effectiveLayer else { return [frame] }
        return Self.subtract(occluderRects, from: frame.intersection(clip))
    }

    /// `rect` minus every rect of `holes`, as disjoint rects.
    nonisolated static func subtract(_ holes: [NSRect], from rect: NSRect) -> [NSRect] {
        var pieces = rect.isEmpty ? [] : [rect]
        for hole in holes {
            pieces = pieces.flatMap { piece -> [NSRect] in
                let cut = piece.intersection(hole)
                guard !cut.isEmpty else { return [piece] }
                return [
                    NSRect(x: piece.minX, y: piece.minY, width: piece.width, height: cut.minY - piece.minY),
                    NSRect(x: piece.minX, y: cut.maxY, width: piece.width, height: piece.maxY - cut.maxY),
                    NSRect(x: piece.minX, y: cut.minY, width: cut.minX - piece.minX, height: cut.height),
                    NSRect(x: cut.maxX, y: cut.minY, width: piece.maxX - cut.maxX, height: cut.height),
                ].filter { $0.width > 0 && $0.height > 0 }
            }
        }
        return pieces
    }

    /// Whether the panel takes the mouse at `point` (window coordinates):
    /// over a modal or dimming overlay's window, a modal region, or an
    /// overlay that does not pass clicks through.
    func acceptsMouse(at point: NSPoint) -> Bool {
        interactiveRegions().contains { $0.contains(point) } || agentCursorTag(atPanelPoint: point) != nil
    }

    /// Input-blocking rects, window coordinates (cached until something changes).
    func interactiveRegions() -> [NSRect] {
        if let cachedRegions { return cachedRegions }
        let regions = buildInteractiveRegions()
        cachedRegions = regions
        return regions
    }

    private func buildInteractiveRegions() -> [NSRect] {
        let bounds = panel.overlayContainer.bounds
        return handles.flatMap { handle -> [NSRect] in
            let options = handle.options
            if options.dimsContent || (options.isModal && options.modalRegion == nil) { return [bounds] }
            var rects: [NSRect] = []
            if let region = options.modalRegion { rects.append(region) }
            if !options.passesThroughClicks {
                let visible = visibleRegion(of: handle)
                rects += clickRegions(of: handle).map { regions in
                    regions.flatMap { region in visible.map { $0.intersection(region) } }.filter { !$0.isEmpty }
                } ?? visible
            }
            return rects
        }
    }
}

extension WindowOverlayHost {
    func remove(_ handle: OverlayHandle) {
        handles.removeAll { $0 === handle }
        cachedRegions = nil
        if let observer = handle.frameObserver { NotificationCenter.default.removeObserver(observer) }
        handle.frameObserver = nil
        handle.content.postsFrameChangedNotifications = handle.contentPostedFrameChanges
        let scrims = [panel.paneContainer, panel.windowContainer, panel.modalContainer].flatMap { container in
            container.subviews.filter { $0.identifier?.rawValue == "overlay-scrim-\(handle.id)" }
        }
        let shown = (handle.clipView.map { [$0] } ?? [handle.content]) + scrims
        handle.clipView = nil
        if handle.options.kind == .dialog, !isTearingDown {
            // The fading dialog keeps no keyboard focus: a Return in the fade would press it again.
            if let responder = responderWindow?.firstResponder as? NSView, responder.isDescendant(of: handle.content) {
                makeOverlayFirstResponder(nil)
            }
            fadeOut(shown, content: handle.content)
        } else {
            handle.content.removeFromSuperview()
            shown.forEach { $0.removeFromSuperview() }
        }
        if handle.options.isModal { endModal() }
        updateMouseRouting()
        updateEscapeMonitor()
        syncPanel()
        onBlockingChange?()
    }

    /// Ends every fade-out that began more than ``staleFadeAge`` ago (`now`, system uptime): its completion was lost.
    func endStaleFades(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        for (_, fade) in fades.sorted(by: { $0.key < $1.key }) where now - fade.began > Self.staleFadeAge { fade.end() }
    }

    /// A dialog and its scrim fade out (POLISH: no flash) where they were: the card on `fadeOut`,
    /// faster than it came, shrinking a little toward `Motion.panelCloseScale` (only the fade under
    /// Reduce Motion), and the scrim on `scrim`, in step with the inactive-window tint lifting as the
    /// window takes key back. The dialog is already gone: it takes no input, and the window under it
    /// is usable at once. A view leaves only if it is still where the fade found it: a dialog
    /// presented again meanwhile, here or in another window (its tab moved there), stays where it went.
    private func fadeOut(_ views: [NSView], content: NSView) {
        fadingOut += 1
        let fadeID = nextFadeID; nextFadeID += 1
        let contentID = ObjectIdentifier(content); activeFadeID[contentID] = fadeID
        let parents = (views + [content]).map { ($0, $0.superview) }
        let scrims = views.filter { $0 is OverlayScrimView }, cards = views.filter { !($0 is OverlayScrimView) }
        if let layer = content.layer {
            let center = CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
            Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: Motion.scale(Motion.panelCloseScale, about: center, in: layer)),
                                movementFade: .fadeOut)
        }
        let finished = OverlayCountdown(scrims.isEmpty ? 1 : 2) { [weak self] in
            guard let self, fades.removeValue(forKey: fadeID) != nil else { return }
            fadingOut -= 1
            let ownsContent = activeFadeID[contentID] == fadeID; if ownsContent { activeFadeID.removeValue(forKey: contentID) }
            let presented = handles.contains { $0.content === content }
            for (view, parent) in parents where parent != nil && view.superview === parent && !((presented || !ownsContent) && view === content) {
                view.removeFromSuperview()
                view.alphaValue = 1
                if view === content, let layer = view.layer {
                    layer.removeAnimation(forKey: "sublayerTransform")
                    layer.sublayerTransform = CATransform3DIdentity
                }
            }
            syncPanel()
        }
        fades[fadeID] = (ProcessInfo.processInfo.systemUptime, { finished.finish() })
        Motion.overlays.animate(.fadeOut, in: cards.first, {
            cards.forEach { $0.animator().alphaValue = 0 }
        }, completion: { finished.done() })
        guard !scrims.isEmpty else { return }
        Motion.overlays.animate(.scrim, in: scrims.first, {
            scrims.forEach { $0.animator().alphaValue = 0 }
        }, completion: { finished.done() })
    }

    /// Places `handle` in panel coordinates, which are the window's own.
    func layout(_ handle: OverlayHandle) {
        cachedRegions = nil
        if isAppHost { return layoutAppPanel() }
        let bounds = panel.overlayContainer.bounds.isEmpty ? (window?.contentView?.bounds ?? .zero) : panel.overlayContainer.bounds
        guard case .pane(let clip) = handle.options.effectiveLayer, let clipView = handle.clipView else {
            handle.content.setFrameOrigin(Self.origin(for: handle.content.frame.size, options: handle.options, in: bounds))
            return updateMouseRouting()
        }
        // Placed inside its pane; the clip view masks the occluders out.
        clipView.frame = clip
        let origin = Self.origin(for: handle.content.frame.size, options: handle.options, in: clip)
        handle.content.setFrameOrigin(NSPoint(x: origin.x - clip.minX, y: origin.y - clip.minY))
        let visible = Self.subtract(occluderRects, from: clip).map { $0.offsetBy(dx: -clip.minX, dy: -clip.minY) }
        clipView.setVisibleRects(visible, whole: occluderRects.allSatisfy { !$0.intersects(clip) })
        updateMouseRouting()
    }

    /// Where an overlay of `size` goes, clamped inside `bounds` (8 pt inset). A dialog takes no inset: its view fills its
    /// region (the window, or the tab) and centers the card in it, so an inset pushed every dialog 8 pt off center.
    nonisolated static func origin(for size: NSSize, options: OverlayOptions, in bounds: NSRect) -> NSPoint {
        if options.kind == .attached || options.pinsToAnchor, let anchor = options.anchor { return anchor.origin }
        let inset: CGFloat = options.kind == .dialog ? 0 : 8
        var origin: NSPoint
        switch (options.kind, options.anchor) {
        case (.dialog, let anchor?):
            origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.midY - size.height / 2)
        case (.dialog, nil), (.tooltip, nil), (.popover, nil), (.menu, nil), (.dragGhost, nil), (.attached, nil):
            origin = NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
        case (.toast, let anchor):
            let area = anchor ?? bounds
            origin = NSPoint(x: area.midX - size.width / 2, y: area.minY + 24)
        case (.dragGhost, let anchor?), (.attached, let anchor?):
            origin = anchor.origin
        case (.tooltip, let anchor?):
            // Below the anchor; above it when there is no room below.
            let below = anchor.minY - 4 - size.height
            origin = NSPoint(x: anchor.minX, y: below >= bounds.minY + inset ? below : anchor.maxY + 4)
        case (.popover, let anchor?), (.menu, let anchor?):
            // Below the anchor; above it when there is no room below.
            let gap = PopupPlacement.defaultGap
            let below = anchor.minY - gap - size.height
            origin = NSPoint(x: anchor.minX, y: below >= bounds.minY + inset ? below : anchor.maxY + gap)
        }
        origin.x = min(max(origin.x, bounds.minX + inset), max(bounds.minX + inset, bounds.maxX - size.width - inset))
        origin.y = min(max(origin.y, bounds.minY + inset), max(bounds.minY + inset, bounds.maxY - size.height - inset))
        return origin
    }

    func layoutAppPanel() {
        let size = handles.reduce(NSSize.zero) { NSSize(width: max($0.width, $1.content.frame.width),
                                                        height: max($0.height, $1.content.frame.height)) }
        let screen = Self.appHostScreenFrame()
        panel.setFrame(NSRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                              width: size.width, height: size.height), display: true)
        for handle in handles { handle.content.setFrameOrigin(.zero) }
    }
}

/// Runs its body once, when the last of `count` parts calls `done()` (a dialog's card and scrim
/// fading out on their own tokens).
@MainActor
final class OverlayCountdown {
    private var left: Int
    private var body: (() -> Void)?

    init(_ count: Int, _ body: @escaping () -> Void) {
        left = count
        self.body = body
    }

    func done() {
        left -= 1
        guard left <= 0 else { return }
        finish()
    }

    /// Runs the body now, once, whatever parts are still out (a fade whose completion was lost).
    func finish() {
        guard let body else { return }
        self.body = nil
        body()
    }
}

@MainActor
private enum OverlayFadeHelper {
    static func isClosing(_ view: NSView, active: [ObjectIdentifier: Int]) -> Bool {
        if active[ObjectIdentifier(view)] != nil { return true }
        guard let layer = view.layer else { return false }
        return layer.animation(forKey: "opacity") != nil || layer.animation(forKey: "sublayerTransform") != nil
    }

    static func hideForEntrance(_ views: [NSView], keeping content: NSView?, at opacity: Float?, active: [ObjectIdentifier: Int]) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for view in views {
            view.wantsLayer = true
            guard let layer = view.layer else { continue }
            if view === content, let opacity { layer.opacity = opacity } else if !isClosing(view, active: active) { layer.opacity = 0 }
        }
    }

    static func animateIn(_ content: NSView, scrim: NSView?, closing: Bool, fromOpacity: Float?) {
        content.wantsLayer = true
        if let layer = content.layer {
            Motion.overlays.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: closing ? fromOpacity : Float(0))
            let center = CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
            Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: CATransform3DIdentity), spring: .appear,
                                from: closing ? nil : NSValue(caTransform3D: Motion.scale(Motion.panelOpenScale, about: center, in: layer)))
        }
        guard let scrim else { return }
        scrim.wantsLayer = true
        if let layer = scrim.layer { Motion.overlays.set(layer, "opacity", to: Float(1), fade: .scrim, from: Float(0)) }
    }
}
