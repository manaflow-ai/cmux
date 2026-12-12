import AppKit
import ObjectiveC

/// A middle click on a row of an open menu. AppKit's menu tracking runs a row only on a left or right
/// release; a middle release does nothing, and the tracking loop never reaches local event monitors. While
/// the menu is open this watches the middle button (a listen-only event tap on this process, else the
/// button's state on each run-loop turn, which needs no permission), and on its release hands the
/// highlighted row and the held modifiers to `onMiddleClick` and closes the menu. Chrome opens a
/// middle-clicked row of its Back/Forward menus in a new tab (Leo, 2026-12-12: "when right clicking the
/// forward back; we nede to be able to middle click the rows to have that open in new tabs").
///
/// A seam adapter: the event tap's and the timer's callbacks are the only places that enter the main actor.
@MainActor final class MenuMiddleClickWatcher: NSObject, NSMenuDelegate {
    private let onMiddleClick: @MainActor (NSMenuItem, NSEvent.ModifierFlags) -> Void
    private weak var menu: NSMenu?
    private var highlighted: NSMenuItem?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var poll: Timer?
    private var middleWasDown = false
    /// The row a middle click ran, so AppKit running the same row too (were it ever to) opens it once.
    private(set) var ranRow = false

    /// The associated-object key: a selector's address is fixed for the process's life.
    private static var key: UnsafeRawPointer { unsafeBitCast(#selector(menuDidClose(_:)), to: UnsafeRawPointer.self) }

    private init(onMiddleClick: @escaping @MainActor (NSMenuItem, NSEvent.ModifierFlags) -> Void) {
        self.onMiddleClick = onMiddleClick
    }

    /// Makes `menu`'s rows middle-clickable; the watcher lives as long as the menu.
    static func attach(to menu: NSMenu, onMiddleClick: @escaping @MainActor (NSMenuItem, NSEvent.ModifierFlags) -> Void) {
        let watcher = MenuMiddleClickWatcher(onMiddleClick: onMiddleClick)
        watcher.menu = menu
        menu.delegate = watcher
        objc_setAssociatedObject(menu, key, watcher, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// True when a middle click already ran a row of `menu` (its action then does nothing more).
    static func middleClickRan(in menu: NSMenu?) -> Bool {
        guard let menu else { return false }
        return (objc_getAssociatedObject(menu, key) as? MenuMiddleClickWatcher)?.ranRow ?? false
    }

    func menuWillOpen(_ menu: NSMenu) {
        ranRow = false
        highlighted = nil
        middleWasDown = NSEvent.pressedMouseButtons & 4 != 0
        start()
    }

    func menuDidClose(_ menu: NSMenu) { stop() }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) { highlighted = item }

    private func start() {
        stop()
        let mask = CGEventMask(1 << CGEventType.otherMouseUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if type == .otherMouseUp, event.getIntegerValueField(.mouseEventButtonNumber) == 2, let refcon {
                let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
                let watcher = Unmanaged<MenuMiddleClickWatcher>.fromOpaque(refcon).takeUnretainedValue()
                // main-proof: the tap's run-loop source is added to the main run loop only (start()).
                MainActor.assumeIsolated { watcher.middleReleased(flags: flags) }
            }
            return Unmanaged.passUnretained(event)
        }
        if let port = CGEvent.tapCreateForPid(pid: getpid(), place: .headInsertEventTap, options: .listenOnly,
                                              eventsOfInterest: mask, callback: callback,
                                              userInfo: Unmanaged.passUnretained(self).toOpaque()) {
            tap = port
            tapSource = CFMachPortCreateRunLoopSource(nil, port, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
        }
        // The button's state as well: a tap this process may not create, or one the system turned off.
        // wakeup-allow: polls only while a Back/Forward menu is open (menuWillOpen to menuDidClose); AppKit menu tracking delivers no middle-button event to any monitor
        // concurrency-allow: a repeating poll of the mouse button during menu tracking, never a deadline or animation frame
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            // main-proof: the timer is scheduled on RunLoop.main only.
            MainActor.assumeIsolated { self?.pollButton() }
        }
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }

    private func stop() {
        poll?.invalidate()
        poll = nil
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        tap = nil
        tapSource = nil
    }

    private func pollButton() {
        let down = NSEvent.pressedMouseButtons & 4 != 0
        defer { middleWasDown = down }
        if middleWasDown, !down { middleReleased(flags: NSEvent.modifierFlags) }
    }

    /// The middle button came up while the menu was open (internal: tests drive it, as no synthetic click reaches menu tracking).
    func middleReleased(flags: NSEvent.ModifierFlags) {
        guard !ranRow, let menu, let item = highlighted ?? menu.highlightedItem, item.isEnabled,
              !item.isSeparatorItem, item.submenu == nil else { return }
        ranRow = true
        stop()
        menu.cancelTracking()
        onMiddleClick(item, flags)
    }
}
