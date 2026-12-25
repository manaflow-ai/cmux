public import AppKit
import CCmuxLaunchShellFFI
import CmuxNextCompat
import CmuxNextWakeups
import ImageIO

/// The plan's colors and appearance, for the plain shell and the bare launch's content.
public struct LaunchShellLook {
    public let background: NSColor
    public let bar: NSColor
    public let dark: Bool

    public init(background: NSColor, bar: NSColor, dark: Bool) {
        self.background = background; self.bar = bar; self.dark = dark
    }

    /// The layout cache's last look of `window`: its theme's backdrop and bar, and its appearance.
    init(cached window: LayoutCacheWindow) {
        let color = { (c: [UInt8]) -> NSColor in
            guard c.count == 4 else { return .windowBackgroundColor }
            return NSColor(srgbRed: CGFloat(c[0]) / 255, green: CGFloat(c[1]) / 255, blue: CGFloat(c[2]) / 255, alpha: c[3] == 0 ? 1 : CGFloat(c[3]) / 255) // colour-allow: the saved theme's own colors from the layout cache, before the theme loads
        }
        self.init(background: color(window.theme.backgroundRgba), bar: color(window.theme.barRgba), dark: window.appearance == .dark)
    }
}

/// The launch record's and the image store's paths in the app's Application Support folder.
public struct LaunchShellPaths {
    public init() {}
    public static func record(in support: URL) -> URL { support.appending(path: "launch-record.bin", directoryHint: .notDirectory) }
    public static func images(in support: URL) -> URL { support.appending(path: "launch-images", directoryHint: .isDirectory) }

    /// The first part of every image key, from the bundle's version and commit: a new build never
    /// draws an old build's image. Only characters a key component allows (cmux-launch-shell `ImageKey`).
    public nonisolated static func build(info: [String: Any]) -> String {
        let request = ["version": info["CFBundleVersion"] as? String, "commit": info["CMUXCommit"] as? String]
        return DesignCore.value("launch.shellBuildKey", request, else: "unknown") // cmux-design-core `launch/shell.rs` `build_key`
    }
}

/// The plan, and the image decoded on its own queue (never the launch reads' lane).
@MainActor final class LaunchShellPrepared {
    let frame: CGRect
    let look: LaunchShellLook
    let reason: UInt8
    /// Nothing to restore (a fresh install, or no window at the last quit); `usesSavedFrame` is true when `frame` came from saved geometry.
    let usesDefaultFrame: Bool; let usesSavedFrame: Bool
    let imagePath: String?
    private let decoded = DecodedImage()
    private var decodeWaiter: (@MainActor (CGImage?) -> Void)?

    /// The plan carries the saved window's colours (a plan with no saved window leaves them all zero).
    static func hasLook(_ plan: CmuxLaunchShellPlan) -> Bool {
        plan.background_rgba != (0, 0, 0, 0) || plan.bar_rgba != (0, 0, 0, 0)
    }

    /// `cachedFrame`: the layout cache's front window, where the real window opens when the
    /// launch record has no frame (`WindowManager.makeController`): stage 0 stands at the same place.
    /// `cachedLook`: that window's last theme, painted when the plan carries no colours.
    init(plan: CmuxLaunchShellPlan, cachedFrame: CGRect? = nil, cachedLook: LaunchShellLook? = nil) {
        var plan = plan
        if plan.uses_default_frame, let cachedFrame {
            frame = cachedFrame
        } else if plan.uses_default_frame {
            // The real window's own default (1100 x 720, centered): the swap cannot jump.
            let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            frame = CGRect(x: visible.midX - 550, y: visible.midY - 360, width: 1100, height: 720).integral
        } else {
            frame = CGRect(x: plan.frame_x, y: plan.frame_y, width: plan.frame_width, height: plan.frame_height)
        }
        let color = { (c: (UInt8, UInt8, UInt8, UInt8)) in
            NSColor(srgbRed: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: c.3 == 0 ? 1 : CGFloat(c.3) / 255) // colour-allow: the saved theme's own colors from the launch record, before the theme loads
        }
        let saved = LaunchShellLook(background: color(plan.background_rgba), bar: color(plan.bar_rgba), dark: plan.appearance == 1)
        look = Self.hasLook(plan) ? saved : cachedLook ?? saved
        reason = plan.reason; usesDefaultFrame = plan.uses_default_frame; usesSavedFrame = !plan.uses_default_frame || cachedFrame != nil
        let path = withUnsafeBytes(of: &plan.image_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        imagePath = plan.reason == 0 && !path.isEmpty ? path : nil
    }

    init(frame: CGRect, look: LaunchShellLook, imagePath: String?, reason: UInt8 = 0,
         usesDefaultFrame: Bool = false, usesSavedFrame: Bool = true) {
        self.frame = frame; self.look = look; self.reason = reason
        self.usesDefaultFrame = usesDefaultFrame; self.usesSavedFrame = usesSavedFrame; self.imagePath = imagePath
    }

    func decode(_ path: String, mark: @escaping @Sendable (String) -> Void) {
        let shouldStart = decoded.state.withLock { state -> Bool in
            guard !state.discarded else { return false }
            state.pending = true
            return true
        }
        guard shouldStart else { return }
        // The first frame uses it at once if ready, or picks it up asynchronously before the real window opens.
        DispatchQueue.global(qos: .userInitiated).async { [weak self, decoded] in
            if decoded.state.withLock({ $0.discarded }) {
                decoded.state.withLock { $0.pending = false }
                return
            }
            let image: CGImage?
            if let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) {
                image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            } else {
                image = nil
            }
            let kept = decoded.state.withLock { state -> Bool in
                state.pending = false
                if state.discarded { state.image = nil; return false }
                state.image = image
                return true
            }
            guard kept else { return }
            if image != nil { mark("launch_shell.image_decoded") }
            MainDelivery().run { [weak self] in
                self?.deliverDecoded(image)
            }
        }
    }

    /// True while the background decode started in `main` is still running.
    var isDecoding: Bool { decoded.state.withLock { $0.pending } }

    /// Runs `body` once when the background decode finishes (at once if it already finished).
    func whenDecoded(_ body: @escaping @MainActor (CGImage?) -> Void) {
        let snapshot = decoded.state.withLock { ($0.pending, $0.image) }
        if !snapshot.0 {
            body(snapshot.1)
        } else {
            decodeWaiter = body
        }
    }

    /// Cancels any pending waiter and releases the decoded full-window CGImage so it is not retained after stage 0 closes or is skipped.
    func releaseImage() {
        decodeWaiter = nil
        decoded.state.withLock {
            $0.discarded = true
            $0.image = nil
        }
    }

    private func deliverDecoded(_ image: CGImage?) {
        guard let waiter = decodeWaiter else { return }
        decodeWaiter = nil
        waiter(image)
    }

    /// The decoded image, if the decode finished: never blocks the main thread.
    func image() -> CGImage? { decoded.state.withLock { $0.image } }

    /// The image and completion state the decode queue hands to the main thread.
    private final class DecodedImage: Sendable {
        struct State: Sendable {
            var image: CGImage?
            var pending = false
            var discarded = false
        }
        let state = Mutex(State())
    }
}
