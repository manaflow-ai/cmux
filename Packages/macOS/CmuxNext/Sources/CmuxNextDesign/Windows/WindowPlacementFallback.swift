public import AppKit

/// Keeps restored windows on screen: the saved frame on today's displays
/// (`WindowPlacement.restoredFrame`, #25568).
@MainActor public struct WindowPlacementFallback {
    public init() {}
    public static func visible(_ frame: CGRect, display: String?) -> CGRect {
        let screens = NSScreen.screens.map { (id: displayID(of: $0), visible: $0.visibleFrame) }
        return WindowPlacement.restoredFrame(frame, display: display, screens: screens)
    }

    /// Stable id of the display showing `screen` (survives reconnects).
    public static func displayID(of screen: NSScreen) -> String? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// The screen `frame` belongs on: `preferred` when non-nil, else the screen with the largest
    /// intersection with `frame`, else the screen whose center is nearest `frame`'s center. Used
    /// when a window may already be ordered out (`window.screen` can be nil after `orderOut`).
    public static func screen(for frame: CGRect, preferred: NSScreen?) -> NSScreen? {
        if let preferred { return preferred }
        let screens = NSScreen.screens
        guard let index = screenIndex(for: frame, in: screens.map(\.frame)) else { return NSScreen.main }
        return screens[index]
    }

    /// The screen to constrain `frame` against: prefers the screen with the largest overlap with
    /// the window's title bar (preserving windows spanning vertically stacked displays), falling
    /// back to full-frame largest overlap / nearest center, and `fallback` only when no screens
    /// are reported.
    public static func screenContaining(_ frame: CGRect, fallback: NSScreen?) -> NSScreen? {
        let screens = NSScreen.screens
        guard let index = constrainScreenIndex(for: frame, in: screens.map(\.frame)) else { return fallback }
        return screens[index]
    }

    /// Pure screen selection for `constrainFrameRect`: prefers the display holding the window's
    /// top 28 pt title bar, else full-frame largest overlap / nearest center.
    public nonisolated static func constrainScreenIndex(for frame: CGRect, in displayFrames: [CGRect]) -> Int? {
        guard !displayFrames.isEmpty else { return nil }
        let titleBar = CGRect(x: frame.minX, y: frame.maxY - 28, width: frame.width, height: 28)
        let titleArea = { (rect: CGRect) -> CGFloat in
            let hit = rect.intersection(titleBar)
            return hit.isNull ? 0 : hit.width * hit.height
        }
        if let best = displayFrames.indices.max(by: { titleArea(displayFrames[$0]) < titleArea(displayFrames[$1]) }),
           titleArea(displayFrames[best]) > 0 {
            return best
        }
        return screenIndex(for: frame, in: displayFrames)
    }

    /// Pure screen selection for `frame` across display frames: largest overlap, else nearest center.
    public nonisolated static func screenIndex(for frame: CGRect, in displayFrames: [CGRect]) -> Int? {
        guard !displayFrames.isEmpty else { return nil }
        let area = { (rect: CGRect) -> CGFloat in
            let hit = rect.intersection(frame)
            return hit.isNull ? 0 : hit.width * hit.height
        }
        if let best = displayFrames.indices.max(by: { area(displayFrames[$0]) < area(displayFrames[$1]) }),
           area(displayFrames[best]) > 0 {
            return best
        }
        let cx = frame.midX, cy = frame.midY
        return displayFrames.indices.min { a, b in
            let da = (displayFrames[a].midX - cx) * (displayFrames[a].midX - cx) + (displayFrames[a].midY - cy) * (displayFrames[a].midY - cy)
            let db = (displayFrames[b].midX - cx) * (displayFrames[b].midX - cx) + (displayFrames[b].midY - cy) * (displayFrames[b].midY - cy)
            return da < db
        }
    }
}

/// Guards the launch window against unwanted post-open jumps when deferred session restore finishes
/// (`WindowManager.adoptLaunchWindow` / `placeLaunchWindow`). Never moves the window if the person
/// already dragged or resized it after it appeared, or if it already opened at a grabbable saved
/// frame with no `LaunchDisplay` override.
public struct LaunchWindowFrameGuard: Sendable {
    public var initialFrame: CGRect?
    public var openedWithSavedFrame = false
    public var openedWindowID: String?
    public var movedByUser = false

    public init() {}

    @MainActor public mutating func noteOpened(savedFrame: Bool, windowID: String? = nil) {
        openedWithSavedFrame = savedFrame
        openedWindowID = windowID
        movedByUser = false
    }

    @MainActor public mutating func notePresented(_ window: NSWindow?) {
        initialFrame = window?.frame
        movedByUser = false
    }

    public mutating func noteGeometryChanged() { movedByUser = true }

    @MainActor @discardableResult public func placeIfAllowed(
        _ window: NSWindow?,
        restored frame: CGRect,
        display: String?,
        defaultSize: CGSize,
        adoptedWindowID: String? = nil
    ) -> Bool {
        guard let window else { return false }
        let visible = WindowPlacementFallback.visible(frame, display: display)
        let target = LaunchDisplay.placed(visible, defaultSize: defaultSize) ?? visible
        let connected = NSScreen.screens
        let displayGone = !connected.isEmpty && (display.map { id in !connected.contains { WindowPlacementFallback.displayID(of: $0) == id } } ?? false)
        guard Self.shouldReposition(
            currentFrame: window.frame,
            initialFrame: initialFrame,
            targetFrame: target,
            openedWithSavedFrame: openedWithSavedFrame,
            openedWindowID: openedWindowID,
            adoptedWindowID: adoptedWindowID,
            movedByUser: movedByUser,
            inLiveResize: window.inLiveResize,
            launchDisplayVisible: LaunchDisplay.currentVisibleFrame,
            savedDisplayDisconnected: displayGone,
            screens: connected.map(\.visibleFrame)
        ) else { return false }
        return WindowPlacement.placeLaunch(window, at: frame, display: display, defaultSize: defaultSize)
    }

    public nonisolated static func shouldReposition(
        currentFrame: CGRect,
        initialFrame: CGRect?,
        targetFrame: CGRect,
        openedWithSavedFrame: Bool,
        openedWindowID: String? = nil,
        adoptedWindowID: String? = nil,
        movedByUser: Bool,
        inLiveResize: Bool,
        launchDisplayVisible: CGRect?,
        savedDisplayDisconnected: Bool = false,
        screens: [CGRect]
    ) -> Bool {
        if movedByUser || inLiveResize { return false }
        if let initialFrame, currentFrame.integral != initialFrame.integral { return false }
        if currentFrame.integral == targetFrame.integral { return false }
        let sameWindow = openedWindowID == nil || adoptedWindowID == nil || openedWindowID == adoptedWindowID
        if openedWithSavedFrame, sameWindow {
            if let launchDisplayVisible {
                if WindowPlacement.canGrabTitleBar(of: currentFrame, on: launchDisplayVisible) { return false }
            } else if savedDisplayDisconnected {
                if screens.contains(where: { $0.contains(currentFrame) }) { return false }
            } else if screens.isEmpty || screens.contains(where: { WindowPlacement.canGrabTitleBar(of: currentFrame, on: $0) }) {
                return false
            }
        }
        return true
    }
}
