import AppKit
import CmuxNextWakeups

/// Guards an in-flight vertical tab press or drag against Escape, app switches, and orphaned
/// mouse-ups so `drag` and `press` cannot remain stuck and freeze hover or hover-expansion.
@MainActor final class VerticalTabDragGuard {
    private weak var list: VerticalTabListView?
    private var localMonitor: Any?
    private var globalMonitor: Any?
    var leftButtonIsDown: @MainActor () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }

    init(list: VerticalTabListView) {
        self.list = list
    }

    var isInstalled: Bool { localMonitor != nil || globalMonitor != nil }

    func install() {
        if localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
                MainDelivery().run { [weak self] in self?.handleGlobalMouseUp() }
            }
        }
    }

    func remove() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
    }

    /// Processes a local event before AppKit dispatches it; returns nil when Escape cancels a drag.
    func handle(_ event: NSEvent) -> NSEvent? {
        guard let list, list.press != nil || list.drag != nil else {
            remove()
            return event
        }
        switch event.type {
        case .keyDown:
            guard event.keyCode == 53, list.drag != nil else { return event }
            list.cancelDrag()
            return nil
        case .leftMouseDown:
            list.cancelDrag()
            return event
        case .leftMouseUp:
            MainDelivery().later { [weak self] in self?.cancelIfUnresolved() }
            return event
        default:
            return event
        }
    }

    func handleGlobalMouseUp() {
        list?.cancelDrag()
    }

    func cancelIfUnresolved() {
        guard let list, list.press != nil || list.drag != nil, !leftButtonIsDown() else { return }
        list.cancelDrag()
    }
}
