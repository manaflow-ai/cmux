import AppKit
import CmuxNextDesign
import CmuxNextWakeups

/// Guards an in-flight vertical tab press or drag against Escape, app deactivation, and orphaned
/// mouse-ups so `drag` and `press` cannot remain stuck and freeze hover or hover-expansion.
@MainActor final class VerticalTabDragGuard: KeyFamilyFollowing {
    private weak var list: VerticalTabListView?
    private(set) var localMonitor: Any?
    private(set) var globalMonitor: Any?
    private(set) weak var followedWindow: NSWindow?
    var leftButtonIsDown: @MainActor () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    var isAppActive: @MainActor () -> Bool = { NSApp?.isActive ?? false }

    init(list: VerticalTabListView) {
        self.list = list
    }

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
        if let window = list?.window, followedWindow !== window {
            followedWindow?.unfollowKeyFamily(self)
            followedWindow = window
            window.followKeyFamily(self)
        }
    }

    func remove() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
        followedWindow?.unfollowKeyFamily(self)
        followedWindow = nil
    }

    /// The window left the active key family (Cmd-Tab or focus move): cancel immediately on app
    /// deactivation (even with the button held) or whenever the button is no longer pressed.
    func keyFamilyChanged(inactive: Bool) {
        guard inactive else { return }
        if !isAppActive() || !leftButtonIsDown() {
            list?.cancelDrag()
        }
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
