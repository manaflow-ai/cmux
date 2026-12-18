import AppKit
import ApplicationServices
import CmuxNextCompat
import Foundation
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app-pane-follow")

/// An app pane that keeps showing its app (Leo, 2026-12-15: "kinda cmuxception for dev iterations"): a cmux DEV
/// build relaunched after a rebuild comes back in the same pane, and the window takes the pane's size. Rust
/// decides (cmux-rd-ffi `appPane.follow`, `appPane.resize`, `ui/app_pane_follow.rs`): what an end means, which
/// window is the app's now, when to look again, when to give up, what size to ask. This only reports the
/// session's phases and the pane's size, reads the window list, and does what the answers say.
@MainActor
final class MacScreenAppPaneFollow {
    /// Starts a session on window `id` (the pane's own reconnect).
    private let reconnect: @MainActor (UInt32) -> Void
    /// Covers the pane's failure card with Reconnecting (true) or uncovers it (false).
    private let cover: @MainActor (Bool) -> Void
    /// Rust's follow state, handed back as given.
    private var state: Any = [String: Any]()
    private var poll: Task<Void, Never>?
    private var sizing: Task<Void, Never>?
    private var live = false
    private var attachedWindow: UInt32?
    private var paneSize: CGSize = .zero
    private var paneChangedAt = Date.distantPast
    private var lastAsked: (size: CGSize, at: Date)?

    init(reconnect: @escaping @MainActor (UInt32) -> Void, cover: @escaping @MainActor (Bool) -> Void) {
        self.reconnect = reconnect
        self.cover = cover
    }

    /// The pane closed.
    func stop() {
        poll?.cancel()
        poll = nil
        sizing?.cancel()
        sizing = nil
    }

    // MARK: Session

    /// The session's phase changed: connected on `window`, or ended or failed with the host's reason.
    func sessionChanged(connected: Bool, window: UInt32?, hostReason: String?) {
        live = connected
        if connected, let window {
            guard let record = MacScreenLocalWindows.offered().first(where: { $0.id == window }) else { return }
            attachedWindow = window
            step(["event": "attached", "window": record.asResolveArgument])
            settleSize()
        } else if let hostReason {
            step(["event": "ended", "reason": hostReason, "nowMs": Self.nowMs()])
        }
    }

    private func step(_ event: [String: Any]) {
        guard let answer = RdUI.call("appPane.follow", ["state": state, "event": event]) as? [String: Any] else { return }
        state = answer["state"] ?? state
        cover(answer["cover"] as? String == "reconnecting")
        guard let action = answer["action"] as? [String: Any] else { return }
        switch action["do"] as? String {
        case "reconnect":
            guard let window = (action["window"] as? NSNumber)?.uint32Value else { return }
            logger.info("app pane: reconnecting on window \(window, privacy: .public)")
            reconnect(window)
        case "poll":
            let after = (action["afterMs"] as? NSNumber)?.intValue ?? 250
            poll?.cancel()
            // task-owner: one wait for the app's window to come back; the next step or stop() replaces it.
            poll = Task { [weak self] in
                // wakeup-allow: only while a relaunched app's window is awaited (Rust bounds the wait, then gives up).
                try? await Task.sleep(for: .milliseconds(after))
                guard let self, !Task.isCancelled else { return }
                step(["event": "poll", "windows": MacScreenLocalWindows.offered().map(\.asResolveArgument), "nowMs": Self.nowMs()])
            }
        case "gone":
            logger.info("app pane: the app did not come back")
        default:
            break
        }
    }

    // MARK: Size

    /// The pane's screen area is now `size` (points).
    func paneResized(_ size: CGSize) {
        guard size != paneSize else { return }
        paneSize = size
        paneChangedAt = Date()
        settleSize()
    }

    private func settleSize() {
        guard live, let window = attachedWindow, let frame = MacScreenWindowFrame(window: window) else { return }
        var args: [String: Any] = [
            "pane": ["width": paneSize.width, "height": paneSize.height],
            "window": ["width": frame.size.width, "height": frame.size.height],
            "visible": ["width": frame.visible.width, "height": frame.visible.height],
            "changedAtMs": Self.ms(paneChangedAt), "nowMs": Self.nowMs(), "live": live,
        ]
        if let lastAsked {
            args["last"] = ["width": lastAsked.size.width, "height": lastAsked.size.height, "atMs": Self.ms(lastAsked.at)]
        }
        let answer = RdUI.call("appPane.resize", args) as? [String: Any]
        if let wait = (answer?["waitMs"] as? NSNumber)?.intValue {
            sizing?.cancel()
            // task-owner: one wait for the pane's size to hold; the next size change or stop() replaces it.
            sizing = Task { [weak self] in
                // wakeup-allow: one-shot, only right after the pane's size changed.
                try? await Task.sleep(for: .milliseconds(wait))
                guard let self, !Task.isCancelled else { return }
                settleSize()
            }
        } else if let size = answer?["size"] as? [String: Any],
                  let width = (size["width"] as? NSNumber)?.doubleValue, let height = (size["height"] as? NSNumber)?.doubleValue {
            let wanted = CGSize(width: width, height: height)
            lastAsked = (wanted, Date())
            // The host ends the session on the resize; `appPane.follow` restarts it on the same window.
            frame.resize(to: wanted)
        }
    }

    private static func ms(_ date: Date) -> UInt64 {
        date == .distantPast ? 0 : UInt64(max(0, date.timeIntervalSince1970 * 1_000))
    }

    private static func nowMs() -> UInt64 { ms(Date()) }
}

/// One window of another app through Accessibility: its size, its screen's visible frame, and setting its
/// size. Found among its app's AX windows by its frame (the window server's bounds for its id), public API only.
@MainActor
struct MacScreenWindowFrame {
    private let element: AXUIElement
    let size: CGSize
    /// The visible frame (points) of the screen the window is on; zero when not known.
    let visible: CGSize

    /// Nil without the Accessibility grant, or when the window is not found.
    init?(window id: UInt32) {
        guard AXIsProcessTrusted(),
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [[String: Any]])?.first,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement],
              let element = windows.first(where: { Self.frame(of: $0).map { Self.close($0, bounds) } ?? false }) else { return nil }
        self.element = element
        size = bounds.size
        // CG bounds are top-left global; NSScreen frames are bottom-left: match by the display under the window.
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let screen = CGGetDisplaysWithPoint(center, 1, &display, &count) == .success && count > 0
            ? NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display }
            : nil
        visible = screen?.visibleFrame.size ?? .zero
    }

    /// Asks the window for `size` (points); the app may keep another (its own minimum).
    func resize(to size: CGSize) {
        var wanted = size
        guard let value = AXValueCreate(.cgSize, &wanted) else { return }
        let result = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
        if result != .success { logger.info("app pane: the window kept its size (\(result.rawValue, privacy: .public))") }
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        let position = unsafeDowncast(position, to: AXValue.self)
        let size = unsafeDowncast(size, to: AXValue.self)
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    private static func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }
}
