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
        guard live, let window = attachedWindow else { return }
        sizing?.cancel()
        // task-owner: one size settle: the window's read off the main thread, then one pause when Rust asks for it;
        // the next size change or stop() replaces it.
        sizing = Task { [weak self] in
            guard let frame = await MacScreenWindowFrame.read(window: window), !Task.isCancelled else { return }
            switch self?.resizeStep(window: window, frame: frame) {
            case .again(let milliseconds):
                // wakeup-allow: one-shot, only right after the pane's size changed.
                try? await Task.sleep(for: .milliseconds(milliseconds))
                if !Task.isCancelled { self?.settleSize() }
            case .resize(let size):
                // The host ends the session on the resize; `appPane.follow` restarts it on the same window.
                await MacScreenWindowFrame.resize(window: window, to: size)
            case nil:
                return
            }
        }
    }

    private enum ResizeStep {
        /// Look again after this many milliseconds: the pane's size has not held long enough.
        case again(Int)
        case resize(CGSize)
    }

    /// What Rust says to do with `window`, read as `frame`; nil when nothing is to be done.
    private func resizeStep(window: UInt32, frame: MacScreenWindowFrame) -> ResizeStep? {
        guard live, attachedWindow == window else { return nil }
        let visible = frame.visibleSize
        var args: [String: Any] = [
            "pane": ["width": paneSize.width, "height": paneSize.height],
            "window": ["width": frame.size.width, "height": frame.size.height],
            "visible": ["width": visible.width, "height": visible.height],
            "changedAtMs": Self.ms(paneChangedAt), "nowMs": Self.nowMs(), "live": live,
        ]
        if let lastAsked {
            args["last"] = ["width": lastAsked.size.width, "height": lastAsked.size.height, "atMs": Self.ms(lastAsked.at)]
        }
        let answer = RdUI.call("appPane.resize", args) as? [String: Any]
        if let pause = (answer?["waitMs"] as? NSNumber)?.intValue { return .again(pause) }
        guard let size = answer?["size"] as? [String: Any],
              let width = (size["width"] as? NSNumber)?.doubleValue, let height = (size["height"] as? NSNumber)?.doubleValue else { return nil }
        let wanted = CGSize(width: width, height: height)
        lastAsked = (wanted, Date())
        return .resize(wanted)
    }

    private static func ms(_ date: Date) -> UInt64 {
        date == .distantPast ? 0 : UInt64(max(0, date.timeIntervalSince1970 * 1_000))
    }

    private static func nowMs() -> UInt64 { ms(Date()) }
}

/// One window of another app through Accessibility: its size, the display it is on, and setting its size. Found
/// among its app's AX windows by its frame (the window server's bounds for its id), public API only.
///
/// Each call asks the window server and the other app and waits for the answer, and that app may be hung or
/// starting, so none of it runs on the main thread.
nonisolated struct MacScreenWindowFrame: Sendable {
    let size: CGSize
    /// The display under the window's center; nil when not known.
    private let display: CGDirectDisplayID?

    /// Nil without the Accessibility grant, or when the window is not found.
    @concurrent static func read(window id: UInt32) async -> MacScreenWindowFrame? {
        guard !Task.isCancelled, let (_, bounds) = find(window: id) else { return nil }
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let known = CGGetDisplaysWithPoint(center, 1, &display, &count) == .success && count > 0
        return MacScreenWindowFrame(size: bounds.size, display: known ? display : nil)
    }

    /// Asks the window for `size` (points); the app may keep another (its own minimum).
    @concurrent static func resize(window id: UInt32, to size: CGSize) async {
        var wanted = size
        guard let (element, _) = find(window: id), let value = AXValueCreate(.cgSize, &wanted) else { return }
        let result = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, value)
        if result != .success { logger.info("app pane: the window kept its size (\(result.rawValue, privacy: .public))") }
    }

    /// The visible size (points) of the screen the window is on; zero when not known. CG bounds are top-left
    /// global and NSScreen frames bottom-left, so the screen is matched by the display under the window.
    @MainActor var visibleSize: CGSize {
        guard let display else { return .zero }
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display
        }
        return screen?.visibleFrame.size ?? .zero
    }

    private static func find(window id: UInt32) -> (element: AXUIElement, bounds: CGRect)? {
        guard AXIsProcessTrusted(),
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id)) as? [[String: Any]])?.first,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement],
              let element = windows.first(where: { frame(of: $0).map { close($0, bounds) } ?? false }) else { return nil }
        return (element, bounds)
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero, extent = CGSize.zero
        guard let position = axValue(element, kAXPositionAttribute), AXValueGetValue(position, .cgPoint, &origin),
              let size = axValue(element, kAXSizeAttribute), AXValueGetValue(size, .cgSize, &extent) else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    /// `element`'s attribute when it is an AXValue; another type (an app may answer anything) is nil.
    private static func axValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXValue.self)
    }

    private static func close(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }
}
