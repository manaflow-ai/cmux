public import AppKit

extension TerminalComputerUsePreview {
    /// Which edge or corner is being dragged to resize the card.
    enum ResizeEdge: Equatable {
        case n, s, e, w, nw, ne, sw, se
    }

    /// The widest the card may grow while staying inside ``area`` with its aspect ratio intact.
    var maxWidthInArea: CGFloat {
        let safeAspect = max(aspect, 0.01)
        let byW = max(Self.minWidth, area.width)
        let byH = max(Self.minWidth, area.height / safeAspect)
        return max(Self.minWidth, min(byW, byH))
    }

    /// Which edge or corner `point` (in view bounds, y up) hits for manual resize.
    func resizeEdge(at point: CGPoint) -> ResizeEdge? {
        guard movable, !closeButton.frame.contains(point), !fullButton.frame.contains(point) else { return nil }
        let m = Self.resizeMargin
        let west = point.x <= m
        let east = point.x >= bounds.width - m
        let south = point.y <= m
        let north = point.y >= bounds.height - m
        switch (north, south, east, west) {
        case (true, false, false, true): return .nw
        case (true, false, true, false): return .ne
        case (false, true, false, true): return .sw
        case (false, true, true, false): return .se
        case (true, false, false, false): return .n
        case (false, true, false, false): return .s
        case (false, false, true, false): return .e
        case (false, false, false, true): return .w
        default: return nil
        }
    }

    /// Computes the resized frame for dragging `edge` by AppKit `delta` (y up), preserving `aspect`
    /// and anchoring the opposite edge inside ``area``.
    func resizedFrame(from start: CGRect, edge: ResizeEdge, delta: CGPoint) -> CGRect {
        let safeAspect = max(aspect, 0.01)
        let hasE = edge == .e || edge == .ne || edge == .se
        let hasW = edge == .w || edge == .nw || edge == .sw
        let hasN = edge == .n || edge == .nw || edge == .ne
        let hasS = edge == .s || edge == .sw || edge == .se
        let dw: CGFloat
        if (hasE || hasW) && (hasN || hasS) {
            let dwX = hasE ? delta.x : -delta.x
            let dwY = (hasN ? delta.y : -delta.y) / safeAspect
            dw = abs(dwX) >= abs(dwY) ? dwX : dwY
        } else if hasE {
            dw = delta.x
        } else if hasW {
            dw = -delta.x
        } else if hasN {
            dw = delta.y / safeAspect
        } else {
            dw = -delta.y / safeAspect
        }
        let width = min(maxWidthInArea, max(Self.minWidth, start.width + dw)).rounded()
        let height = (width * safeAspect).rounded()
        let x: CGFloat = if hasW { start.maxX - width } else if hasE { start.minX } else { start.midX - width / 2 }
        // AppKit grows up: dragging north pins minY (bottom); dragging south pins maxY (top).
        let y: CGFloat = if hasS { start.maxY - height } else if hasN { start.minY } else { start.maxY - height }
        let clampedX = min(max(area.minX, x), max(area.minX, area.maxX - width))
        let clampedY = min(max(area.minY, y), max(area.minY, area.maxY - height))
        return CGRect(x: clampedX, y: clampedY, width: width, height: height)
    }

    /// Registers edge resize and body open-hand cursor rects while controls are enabled.
    func configureResizeCursorRects() {
        guard movable, !isHidden else { return }
        let m = Self.resizeMargin
        addCursorRect(CGRect(x: m, y: 0, width: max(0, bounds.width - 2 * m), height: m), cursor: .resizeUpDown)
        addCursorRect(CGRect(x: m, y: max(0, bounds.height - m), width: max(0, bounds.width - 2 * m), height: m), cursor: .resizeUpDown)
        addCursorRect(CGRect(x: 0, y: m, width: m, height: max(0, bounds.height - 2 * m)), cursor: .resizeLeftRight)
        addCursorRect(CGRect(x: max(0, bounds.width - m), y: m, width: m, height: max(0, bounds.height - 2 * m)), cursor: .resizeLeftRight)
        addCursorRect(bounds.insetBy(dx: m, dy: m), cursor: .openHand)
    }

    /// Runs the modal event-tracking loop for an edge/corner drag resize.
    func trackResize(edge: ResizeEdge, start: CGPoint, startFrame: CGRect, window: NSWindow) {
        var resized = false
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(timeIntervalSinceNow: 5),
                                          inMode: .eventTracking, dequeue: true) {
            let delta = CGPoint(x: next.locationInWindow.x - start.x, y: next.locationInWindow.y - start.y)
            if !resized, hypot(delta.x, delta.y) >= 1 { resized = true }
            if resized {
                applyResizeFrame(resizedFrame(from: startFrame, edge: edge, delta: delta))
            }
            if next.type == .leftMouseUp { break }
        }
        if resized { finishResize() }
    }
}
