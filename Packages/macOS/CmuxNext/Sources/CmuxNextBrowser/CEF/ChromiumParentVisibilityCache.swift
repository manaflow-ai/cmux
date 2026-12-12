import AppKit
import CmuxNextCompat
import ObjectiveC

/// Per-run-loop-turn parent `NSWindow` visibility cache attached via ObjC associated objects so a
/// synchronous AppKit/Space fan-out across embedded child `CefNSWindow`s issues one WindowServer
/// IPC per parent instead of O(N).
///
/// A single one-shot `CFRunLoopObserver` (`.beforeWaiting | .afterWaiting | .beforeTimers | .exit`
/// at `CFIndex.max`, on `.commonModes` plus the current mode when distinct, marked as drawing
/// nothing for `CommitBoundaryAudit`) clears the entry at turn end — zero idle wakeups, zero
/// `NotificationCenter` observers, and zero observer-registration-order staleness across Space
/// switches, idle sleep, or busy Source0 turns.
nonisolated enum ChromiumParentVisibilityCache {
    nonisolated final class ObserverToken {
        let observer: CFRunLoopObserver

        init(_ observer: CFRunLoopObserver) {
            self.observer = observer
        }

        func invalidate() {
            CFRunLoopObserverInvalidate(observer)
        }

        deinit {
            // CFRunLoopObserverInvalidate is documented thread-safe in CoreFoundation.
            CFRunLoopObserverInvalidate(observer)
        }
    }

    @MainActor
    final class Entry {
        var occlusionState: UInt?
        var isOnActiveSpace: Bool?
        var observerToken: ObserverToken?

        nonisolated static var key: UnsafeRawPointer {
            unsafeBitCast(Entry.self as AnyClass, to: UnsafeRawPointer.self)
        }

        func invalidateObserver() {
            guard let current = observerToken else { return }
            observerToken = nil
            current.invalidate()
        }
    }

    @MainActor
    static func entry(for parent: NSWindow) -> Entry {
        if let existing = objc_getAssociatedObject(parent, Entry.key) as? Entry { return existing }
        let created = Entry()
        let observer = MainRunLoopObserver.afterCommitObserver(
            activities: [.beforeWaiting, .afterWaiting, .beforeTimers, .exit],
            repeats: false,
            order: CFIndex.max
        ) { [weak parent, weak created] _ in
            guard let parent, let created else { return }
            MainActor.assumeIsolated { // main-proof: attached to CFRunLoopGetMain()
                created.invalidateObserver()
                if objc_getAssociatedObject(parent, Entry.key) as AnyObject? === created {
                    objc_setAssociatedObject(parent, Entry.key, nil, .OBJC_ASSOCIATION_ASSIGN)
                }
            }
        }
        created.observerToken = ObserverToken(observer)
        let runLoop = CFRunLoopGetMain()
        CFRunLoopAddObserver(runLoop, observer, .commonModes)
        if let mode = CFRunLoopCopyCurrentMode(runLoop), mode != .commonModes,
           !CFRunLoopContainsObserver(runLoop, observer, mode) {
            CFRunLoopAddObserver(runLoop, observer, mode)
        }
        objc_setAssociatedObject(parent, Entry.key, created, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return created
    }

    @MainActor
    static func occlusionState(of parent: NSWindow) -> UInt {
        let box = entry(for: parent)
        if let cached = box.occlusionState { return cached }
        let value = parent.occlusionState.rawValue
        box.occlusionState = value
        return value
    }

    @MainActor
    static func isOnActiveSpace(of parent: NSWindow) -> Bool {
        let box = entry(for: parent)
        if let cached = box.isOnActiveSpace { return cached }
        let value = parent.isOnActiveSpace
        box.isOnActiveSpace = value
        return value
    }

    @MainActor
    static func invalidate(for parent: NSWindow) {
        if let existing = objc_getAssociatedObject(parent, Entry.key) as? Entry {
            existing.invalidateObserver()
        }
        objc_setAssociatedObject(parent, Entry.key, nil, .OBJC_ASSOCIATION_ASSIGN)
    }

    @MainActor
    static func hasCachedState(for parent: NSWindow) -> Bool {
        objc_getAssociatedObject(parent, Entry.key) != nil
    }

    @MainActor
    static func observer(for parent: NSWindow) -> CFRunLoopObserver? {
        (objc_getAssociatedObject(parent, Entry.key) as? Entry)?.observerToken?.observer
    }
}
