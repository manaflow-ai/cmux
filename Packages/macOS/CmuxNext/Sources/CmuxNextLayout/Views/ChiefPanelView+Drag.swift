public import AppKit

extension ChiefPanelView {
    override public func mouseDown(with event: NSEvent) {
        guard floating, !inLauncher, !event.modifierFlags.contains(.control), let superview else { return super.mouseDown(with: event) }
        press = (superview.convert(event.locationInWindow, from: nil), frame, expanded, resizeEdges(at: convert(event.locationInWindow, from: nil)), false)
        startDragCancelWatch()
    }

    override public func mouseDragged(with event: NSEvent) {
        guard var press, let superview else { return super.mouseDragged(with: event) }
        let point = superview.convert(event.locationInWindow, from: nil)
        let dx = point.x - press.start.x, dy = point.y - press.start.y
        if !press.moved, hypot(dx, dy) < 3 { return }
        press.moved = true
        self.press = press
        let start = press.frame, least = leastFloating
        var next = start
        if press.edges.isEmpty { next.origin = NSPoint(x: start.minX + dx, y: start.minY + dy) }
        if press.edges.contains(.minX) { next.origin.x = min(start.maxX - least.width, start.minX + dx); next.size.width = start.maxX - next.minX }
        if press.edges.contains(.maxX) { next.size.width = max(least.width, start.width + dx) }
        if press.edges.contains(.minY) { next.origin.y = min(start.maxY - least.height, start.minY + dy); next.size.height = start.maxY - next.minY }
        if press.edges.contains(.maxY) { next.size.height = max(least.height, start.height + dy) }
        next = press.edges.isEmpty ? inside(next).integral : next.intersection(superview.bounds).integral
        frame = next
        expanded = chrome == .rest ? place(resting: next, before: press.expanded).integral : next
    }

    override public func mouseUp(with event: NSEvent) {
        guard let press, let superview else { return super.mouseUp(with: event) }
        self.press = nil
        stopDragCancelWatch()
        guard press.moved else {
            if chrome == .rest { focusChief() }
            return
        }
        let size = superview.bounds.size
        actions.moved(ChiefPanelFrame.fitting(CGRect(x: expanded.minX, y: size.height - expanded.maxY, width: expanded.width, height: expanded.height),
                                              in: size, minimum: leastFloating))
    }

    override public func resetCursorRects() {
        guard floating, !inLauncher else { return }
        addCursorRect(bar.frame, cursor: .openHand)
        guard chrome != .rest else { return }
        let b = Self.resizeBand
        addCursorRect(NSRect(x: 0, y: 0, width: b, height: bounds.height), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: bounds.width - b, y: 0, width: b, height: bounds.height), cursor: .resizeLeftRight)
        addCursorRect(NSRect(x: 0, y: 0, width: bounds.width, height: b), cursor: .resizeUpDown)
        addCursorRect(NSRect(x: 0, y: bounds.height - b, width: bounds.width, height: b), cursor: .resizeUpDown)
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { cancelDrag() }
    }

    override public func cancelOperation(_ sender: Any?) {
        if press != nil { cancelDrag() } else { nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender) }
    }

    func cancelDrag() {
        stopDragCancelWatch()
        guard let press else { return }
        self.press = nil
        if press.moved {
            frame = press.frame
            expanded = press.expanded
        }
    }

    func startDragCancelWatch() {
        stopDragCancelWatch()
        dragCancelMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.press != nil, event.keyCode == 53 else { return event }
            self.cancelDrag()
            return nil
        }
        let nc = NotificationCenter.default
        let names: [Notification.Name] = [
            NSApplication.didResignActiveNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didBecomeKeyNotification,
        ]
        dragCancelObservers = names.map { name in
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let target = note.object as? NSWindow, noteName = note.name
                MainActor.assumeIsolated { // main-proof: observer on queue: .main
                    guard let self else { return }
                    if noteName == NSApplication.didResignActiveNotification { self.cancelDrag(); return }
                    guard let myWindow = self.window, let target else { return }
                    let inFamily = target === myWindow || target.parent === myWindow || myWindow.parent === target
                    if noteName == NSWindow.didResignKeyNotification ? inFamily : !inFamily { self.cancelDrag() }
                }
            }
        }
    }

    func stopDragCancelWatch() {
        if let dragCancelMonitor { NSEvent.removeMonitor(dragCancelMonitor) }
        dragCancelMonitor = nil
        for observer in dragCancelObservers { NotificationCenter.default.removeObserver(observer) }
        dragCancelObservers.removeAll()
    }
}
