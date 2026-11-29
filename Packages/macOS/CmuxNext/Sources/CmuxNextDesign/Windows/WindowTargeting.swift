public import AppKit
import CmuxNextDesignTokens

/// The cmux window a window action (Zoom, Select Next/Previous Window, Close
/// All Windows) acts on: the key window, else the frontmost cmux window,
/// never simply the first window opened (nxdog47: Zoom hit the first window
/// while the app was in the background).
public struct WindowTargeting {
    public var keyWindow: NSWindow?
    /// Every app window, front to back (`NSApp.orderedWindows`).
    public var ordered: [NSWindow]
    /// The cmux shell windows, in the order they were opened.
    public var shells: [NSWindow]

    public init(keyWindow: NSWindow?, ordered: [NSWindow], shells: [NSWindow]) {
        (self.keyWindow, self.ordered, self.shells) = (keyWindow, ordered, shells)
    }

    @MainActor
    public static func current(_ shells: [NSWindow]) -> WindowTargeting {
        WindowTargeting(keyWindow: NSApp.keyWindow, ordered: NSApp.orderedWindows, shells: shells)
    }

    /// The key window when it is a shell, else the frontmost shell (cmux-design-core's `window.target`,
    /// `src/window/targeting.rs`).
    public var target: NSWindow? {
        let ids = WindowIDs(self)
        return ids.window(DesignCore().value("window.target", ids.request, as: UInt64?.self, else: nil))
    }

    /// The shell window `offset` places from the target in the order of `shells`, wrapping; nil with fewer
    /// than two windows. That order does not change when a window comes to the front, so repeated presses
    /// reach each window; front to back, the window a press leaves is next again and a third is not reached
    /// (cmux-design-core's `window.cycled`).
    public func cycled(_ offset: Int) -> NSWindow? {
        let ids = WindowIDs(self)
        var request = ids.request
        request.offset = offset
        return ids.window(DesignCore().value("window.cycled", request, as: UInt64?.self, else: nil))
    }

    /// Closes `window` the way its close button would (its delegate's
    /// `windowShouldClose` decides), also when the window has no close button.
    @MainActor
    public static func close(_ window: NSWindow) {
        guard window.delegate?.windowShouldClose?(window) ?? true else { return }
        window.close()
    }
}

/// The windows of a ``WindowTargeting`` as the opaque ids the ops take: each distinct window its index here.
private struct WindowIDs {
    nonisolated struct Request: Encodable, Sendable {
        var keyWindow: UInt64?
        var ordered: [UInt64]
        var shells: [UInt64]
        var offset: Int?
    }

    private var windows: [NSWindow] = []
    private(set) var request = Request(ordered: [], shells: [])

    init(_ targeting: WindowTargeting) {
        if let key = targeting.keyWindow { request.keyWindow = id(key) }
        for window in targeting.ordered { request.ordered.append(id(window)) }
        for window in targeting.shells { request.shells.append(id(window)) }
    }

    private mutating func id(_ window: NSWindow) -> UInt64 {
        if let index = windows.firstIndex(where: { $0 === window }) { return UInt64(index) }
        windows.append(window)
        return UInt64(windows.count - 1)
    }

    func window(_ id: UInt64?) -> NSWindow? {
        id.flatMap { Int(exactly: $0) }.flatMap { windows.indices.contains($0) ? windows[$0] : nil }
    }
}
