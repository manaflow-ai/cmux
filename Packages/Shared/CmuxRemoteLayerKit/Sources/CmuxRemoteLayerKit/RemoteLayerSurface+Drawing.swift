import AppKit
import CmuxRemoteLayerWire

extension RemoteLayerSurface {
    /// The most a picture may take on the wire: the channel queues at most 4 MiB the peer has not read yet.
    static let maxPictureBytes = 3 * 1024 * 1024

    /// The view drawn by AppKit into a PNG, for cmux's screenshot of its window: at the window's scale, else smaller
    /// until it fits in ``maxPictureBytes``; an empty `png` when nothing fits.
    func picture(id: UInt64) -> RemoteLayerMessage.Picture {
        let content = stage
        guard content.bounds.width >= 1, content.bounds.height >= 1 else {
            return .init(id: id, png: "", scale: 0)
        }
        let bounds = content.bounds
        let custom = onPicture?()
        let encoded = Self.encodePicture(size: bounds.size, scale: window.backingScaleFactor, maxBytes: Self.maxPictureBytes) { rep in
            if let custom {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                NSGraphicsContext.current?.cgContext.draw(custom, in: CGRect(origin: .zero, size: bounds.size))
                NSGraphicsContext.restoreGraphicsState()
            } else {
                content.cacheDisplay(in: bounds, to: rep)
            }
        }
        return .init(id: id, png: encoded?.png.base64EncodedString() ?? "", scale: Double(encoded?.scale ?? 0))
    }

    /// A picture of `size` points as PNG: at `scale` pixels per point, else 1, else 0.5, the first whose base64 fits in
    /// `maxBytes`; `draw` fills a bitmap whose size is in points. Nil when none fits.
    static func encodePicture(size: NSSize, scale: CGFloat, maxBytes: Int, draw: (NSBitmapImageRep) -> Void)
        -> (png: Data, scale: CGFloat)? {
        var scales = [scale, 1, 0.5]
        scales.removeAll { $0 > scale && $0 != 1 }
        for scale in scales {
            let width = Int(size.width * scale), height = Int(size.height * scale)
            guard width > 0, height > 0,
                  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                             bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            rep.size = size
            draw(rep)
            guard let data = rep.representation(using: .png, properties: [:]), (data.count + 2) / 3 * 4 <= maxBytes else { continue }
            return (data, scale)
        }
        return nil
    }

    func applyPendingGeometry() {
        guard let geometry = pendingGeometry else { return }
        pendingGeometry = nil
        apply(geometry)
    }

    /// Sizes the view for `geometry` and draws it in one commit, sent at once. With a fence still in time, that commit
    /// carries it: cmux's frame with the pane's new size shows on screen together with this one, never with a picture of
    /// the old size (PROTOCOL.md, "Resizing in step"). Then `resized` tells cmux it is done.
    ///
    /// Only the view's size changes, inside a canvas (the window) that keeps its size and its top left at the pane's:
    /// resizing a window is a round trip to the window server, and cmux places a canvas it already knows, so a view
    /// that has not caught up never moves on screen; the pane beyond it shows ``backgroundColor``.
    /// `live`: a new size of a pane already shown (a resize), not the first one.
    func apply(_ geometry: RemoteLayerMessage.Geometry, live: Bool = true) {
        let size = NSSize(width: max(geometry.width, 1), height: max(geometry.height, 1))
        let top = NSPoint(x: geometry.screenX, y: geometry.screenY + size.height)
        let canvasSize = canvasSize(for: size, at: top)
        let frame = NSRect(x: top.x, y: top.y - canvasSize.height, width: canvasSize.width, height: canvasSize.height)
        let place = NSRect(x: 0, y: canvasSize.height - size.height, width: size.width, height: size.height)
        let resized = stage.frame.size != size
        let redraw = resized || stage.frame != place || window.frame.size != frame.size
        // Only a resize's draws tell the inbox how long a draw takes; the first layout is no measure of them.
        let timed = resized && live
        if timed {
            liveResizeStep()
            fenceInbox?.drawStarted()
        }
        if redraw {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if window.frame != frame { window.setFrame(frame, display: false) }
            stage.frame = place
            if resized { onResize?(size) }
            // Laid out and drawn now, inside this commit: a view drawn on a later turn would show blank or stale in it.
            canvas.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            // Layer-backed views draw when the commit asks them (Core Animation's display pass), which would be after the
            // fence is in the commit, holding cmux's frame through the drawing: they draw here, before it is taken.
            canvas.layer.map(Self.display)
        } else if window.frame != frame {
            // The pane moved, the canvas did not change: nothing to draw.
            window.setFrameOrigin(frame.origin)
        }
        // Taken after drawing, right before the commit: a fence whose deadline passed meanwhile is let go, not carried.
        // Nothing to draw (the pane came back to the size on screen): they are released below without a commit, which
        // shows cmux's frames held on them with the picture already there, of that size.
        var fences = geometry.fence.map { fenceInbox?.take(through: $0) ?? [] } ?? []
        let carried = fences.first?.number
        if redraw {
            if let fence = fences.first, let layer = canvas.layer, let context = RemoteLayerCoreAnimationContext(layer: layer) {
                context.setFencePort(fence.port)
                // The commit holds its own right to the fence until the window server has it: this one can go now, and
                // cmux's frame is held no longer than the commit takes to arrive.
                RemoteLayerFenceInbox.release(fence.port)
                fences.removeFirst()
            }
            CATransaction.commit()
            CATransaction.flush()
        }
        let committed = DispatchTime.now().uptimeNanoseconds
        if timed { fenceInbox?.drawEnded() }
        // After the commit: cmux's frames held on these (older sizes, drawn over by this one) show together with it.
        fences.forEach { RemoteLayerFenceInbox.release($0.port) }
        // The fence this commit carried, not the one asked for: one let go is answered by the inbox (`fenceReleased`).
        // Before the context, so cmux places a new context on the canvas.
        sizeCommitted = true
        send(.resized(.init(width: size.width, height: size.height, fence: carried, canvasWidth: canvasPlaced ? canvasSize.width : nil,
                            canvasHeight: canvasPlaced ? canvasSize.height : nil, committed: committed)))
        publishContext()
    }

    /// The canvas for a pane of `size` whose top left is at `top`: the size of the screen that point is on (at least
    /// the pane's), kept while the pane stays on that screen and fits, so a live resize never resizes the window. When
    /// that would reach over a screen of another scale (AppKit gives a window the scale of the screen it covers most),
    /// only the part of the pane's screen right of and below the pane, at least the pane.
    func canvasSize(for size: NSSize, at top: NSPoint) -> NSSize {
        guard canvasPlaced else { return size }
        let screens = NSScreen.screens
        let home = screens.first { $0.frame.minX <= top.x && top.x < $0.frame.maxX && $0.frame.minY < top.y && top.y <= $0.frame.maxY }
        if let canvasFit, canvasFit.screen == home?.frame, canvasFit.size.width >= size.width, canvasFit.size.height >= size.height {
            return canvasFit.size
        }
        // Past the screen's size: in steps of 256 points, so a pane growing beyond it resizes the window rarely.
        func roundUp(_ value: CGFloat) -> CGFloat { (value / 256).rounded(.up) * 256 }
        var fit = NSSize(width: max(home?.frame.width ?? 0, roundUp(size.width)), height: max(home?.frame.height ?? 0, roundUp(size.height)))
        if let home {
            let reach = NSRect(x: top.x, y: top.y - fit.height, width: fit.width, height: fit.height)
            if screens.contains(where: { $0 != home && $0.backingScaleFactor != home.backingScaleFactor && $0.frame.intersects(reach) }) {
                fit = NSSize(width: max(size.width, home.frame.maxX - top.x), height: max(size.height, top.y - home.frame.minY))
            }
        }
        canvasFit = (home?.frame, fit)
        return fit
    }

    /// Draws every layer of a tree that waits to draw.
    private static func display(_ layer: CALayer) {
        layer.displayIfNeeded()
        layer.sublayers?.forEach(display)
    }

    /// Clear unless the app sets ``backgroundColor``: the helper's picture is composited over what cmux draws under the
    /// pane (the theme's background, or the window's glass or picture in a see-through window), so Liquid Glass and
    /// other backdrop materials in the view sample that, as in a window of cmux. An opaque canvas here made every glass
    /// surface a flat fill of the theme's background.
    func paintCanvas() {
        canvas.layer?.backgroundColor = backgroundColor?.cgColor
    }

    /// A new size: the live resize starts, or goes on for another 0.15 s.
    func liveResizeStep() {
        resizeQuiet = .now() + .milliseconds(150)
        if !window.liveResizing {
            window.setLiveResize(true)
            onLiveResize?(true)
        }
        liveResizeGeneration += 1
        let generation = liveResizeGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            // Only the newest size's wait ends it.
            guard let self, self.liveResizeGeneration == generation else { return }
            self.endLiveResize()
        }
    }

    func endLiveResize() {
        guard window.liveResizing else { return }
        window.setLiveResize(false)
        // Hover areas follow the views' final frames (not each frame of the resize: the pointer is on cmux's edge).
        input.hover.refreshTrackingAreas(all: true)
        onLiveResize?(false)
        contentChanged()
    }

    func apply(_ appearance: RemoteLayerMessage.Appearance) {
        let named: NSAppearance.Name = appearance.dark ? .darkAqua : .aqua
        window.appearance = NSAppearance(named: named)
        let theme = Theme(isDark: appearance.dark, background: Self.color(appearance.background) ?? .windowBackgroundColor,
                          foreground: Self.color(appearance.foreground) ?? .labelColor,
                          accentColor: Self.color(appearance.accent) ?? .controlAccentColor)
        if theme != self.theme {
            self.theme = theme
            paintCanvas()
            onTheme?(theme)
        }
    }

    /// AppKit draws focus rings, selections and carets from the key state, which it reads when a view redraws.
    func refreshKeyState() {
        func redraw(_ view: NSView) {
            view.needsDisplay = true
            view.subviews.forEach(redraw)
        }
        if let content = window.contentView { redraw(content) }
        contentChanged()
    }

    func publishContext() {
        let id = window.contextID
        guard sizeCommitted, id != 0, id != sentContext else { return }
        sentContext = id
        send(.context(.init(id: id)))
    }

    /// Whether cmux's copy of the tree follows the view: while the pane shows, and while it is hidden once an assistive
    /// app acted on the copy (``RemoteLayerContentView/showToClient()``), so the app reads what its action did.
    private var copyFollows: Bool { !drawingPaused || (isConnected && stage.host == nil && !stage.isHidden) }

    /// After input or a layout pass: a new context id, the text state and the accessibility tree, sent when changed.
    func contentChanged() {
        guard copyFollows else { return }
        if !drawingPaused {
            publishContext()
            let state = input.textState()
            if state != lastTextState {
                lastTextState = state
                send(.textState(state))
            }
        }
        guard !accessibilityPending else { return }
        accessibilityPending = true
        // A live resize lays the view out every frame: its tree goes once the resize stops. A view changing on every
        // input (a drag) sends it at most every `RemoteLayerAccessibilityPacing.interval`. The time stays with drawing
        // the frames.
        if let wait = RemoteLayerAccessibilityPacing.wait(now: .now(), resizeQuiet: resizeQuiet, lastSent: accessibilitySent) {
            DispatchQueue.main.asyncAfter(deadline: wait) { [weak self] in
                self?.accessibilityPending = false
                self?.contentChanged()
            }
            return
        }
        // Once per main-actor turn at most: a layout pass can change many views.
        // task-owner: at most one pending (`accessibilityPending`); it only reads the window's views and sends.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.accessibilityPending = false
            // Not while AppKit may be answering an assistive app. A button the app presses waits 0.1 s in a tracking loop
            // first, AppKit keeps one result for the answer, and reading any element's label can overwrite it: a press
            // that worked was reported as failed (`kAXErrorAttributeUnsupported`), and the app pressed again
            // (2026-12-22). The end of the loop, and of ``takeHostKeyboard()``'s wait, comes back here. Only once cmux
            // has the elements: a client of cmux's copy asks AppKit nothing here, and an open menu is such a loop too,
            // whose items the client has to see.
            guard self.copyFollows, self.stage.host == nil || !self.input.tracking, !self.takingKeyboard else { return }
            if let tree = self.accessibility.treeIfChanged() {
                self.accessibilitySent = .now()
                self.send(.accessibilityTree(.init(nodes: tree, stableIDs: true)))
            }
        }
    }

    // MARK: Drag and drop

    func handleDrag(_ message: RemoteLayerMessage.Drag) {
        let point = window.windowPoint(x: message.x, y: message.y)
        if message.phase == .enter || drag == nil {
            drag = RemoteLayerDragSession(items: message.items, location: point, operations: NSDragOperation(rawValue: message.operations),
                                          window: window)
        }
        guard let session = drag else { return }
        session.draggingLocation = point
        let (operation, accepted) = session.deliver(message.phase, to: session.registeredView(in: window))
        if message.phase == .exit || message.phase == .drop { drag = nil }
        send(.dragReply(.init(seq: message.seq, operation: operation.rawValue, accepted: accepted)))
    }

    static func color(_ hex: String) -> NSColor? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                       blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
}
