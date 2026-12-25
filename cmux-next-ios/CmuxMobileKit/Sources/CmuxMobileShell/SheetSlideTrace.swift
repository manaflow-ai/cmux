#if DEBUG && os(iOS)
import CmuxMobileSupport
import ObjectiveC
import Photos
import QuartzCore
import UIKit

/// `-cmux-mobile-sheet-trace`: every modal presentation's sheet as drawn, one line per display
/// frame, to `Documents/sheet-trace.txt` (PhotosPickerSlideUITests; T53, Aziz 2026-12-06: "the photo
/// library snaps into place").
///
/// Each frame it reads the window's topmost presented controller and the top edge of its
/// presentation's view on screen (presentation layers all the way up, so mid-animation), its
/// opacity as drawn, and the keyboard's drawn top. A presentation is followed from its first frame
/// on screen until it holds still for `stillFrames` frames:
///
///     t=12.3456 ep=3 start vc=PHPickerViewController by=UIHostingController<...> style=1 wall=1796545123.456
///     t=12.3622 ep=3 top=874.00 a=1.000 kb=874.00
///     t=12.8800 ep=3 settled first=874.00 rest=62.00 moved=24 fade=0 frames=31 kb0=508.00 kb1=874.00 kbmoved=19 lag=0.017
///     t=14.0100 ep=3 gone
///
/// `moved` counts the frames drawn away from the resting place: a sheet that slides up is drawn
/// moving over many frames, one presented without animation is drawn in place on its first
/// (`first` = `rest`, `moved=0`). `lag` is how long after its start the sheet was first drawn: within
/// 125 ms on every one read so far but one, a document picker's first open whose first frame came
/// 0.76 s after its start, already at rest, while the recording shows it sliding.
///
/// A controller that comes back on top when the one above it closes (the new-task full-screen cover
/// under its closing + menu) never left the screen and starts no episode; one dismissed and presented
/// again starts a new one. `phlib` counts main-thread opens of the shared photo library
/// (`+[PHPhotoLibrary _sharedPhotoLibrary]`), so a test can check that a composer on screen has not
/// built its picker before the first tap.
///
/// Touches are traced too (``SheetTouchTrace``), one line as each begins and as it lifts.
///
/// `wall` is the wall clock (seconds since 1970) when the presentation began, so a recording of the
/// simulator's screen can be cut to it.
///
/// It adds one view, `probe`, a 1 pt accessibility label in the app's window (`debug.sheet-trace`) from which UI
/// tests read the trace file's path and `phlib`; it changes no other view, responder or presentation.
@MainActor
public final class SheetSlideTrace: NSObject {
    static let flag = "-cmux-mobile-sheet-trace"
    static let traceURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("sheet-trace.txt")
    /// Frames a presentation must hold still (top and opacity) to count as settled.
    private static let stillFrames = 12

    private static var shared: SheetSlideTrace?

    /// Started by the app at launch, before any root view, so it follows every root (the shell and the DEBUG demo pages).
    public static func startIfRequested() {
        guard shared == nil, CommandLine.arguments.contains(flag) else { return }
        shared = SheetSlideTrace()
    }

    private struct Episode {
        let index: Int
        let controller: ObjectIdentifier
        let began: CFTimeInterval
        var firstAt: CFTimeInterval?
        var first: CGFloat?
        var last: CGFloat = 0
        var lastAlpha: Float = 1
        var tops: [CGFloat] = []
        var alphas: [Float] = []
        var keyboard: [CGFloat] = []
        var still = 0
        var settled = false
    }

    private var link: CADisplayLink?
    private let handle: FileHandle?
    private let probe = UILabel(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private let start = CACurrentMediaTime()
    private var episodes = 0
    private var current: Episode?
    /// The controllers episodes followed that are still presented, so one back on top after the one above it
    /// closed is not read again. A controller leaves it when it is dismissed.
    private let traced = NSHashTable<UIViewController>.weakObjects()

    private override init() {
        let url = Self.traceURL
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
        super.init()
        _ = LibraryOpens.installed
        SheetTouchTrace.install { [weak self] line in
            guard let self else { return }
            self.write(String(format: "t=%.4f ", CACurrentMediaTime() - self.start) + line)
        }
        probe.isUserInteractionEnabled = false
        probe.alpha = 0.02
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "debug.sheet-trace"
        probe.accessibilityLabel = "sheet trace probe"
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// A failed write (a full disk) drops the line rather than raising.
    private func write(_ line: String) {
        try? handle?.write(contentsOf: Data((line + "\n").utf8))
    }

    private var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    /// The window that shows the app's presentations: the key one, or the scene's first normal-level window
    /// while a presentation's own window holds the key.
    private var appWindow: UIWindow? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return windows.first { $0.isKeyWindow && $0.rootViewController != nil && $0.windowLevel == .normal }
            ?? windows.first { $0.rootViewController != nil && $0.windowLevel == .normal }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let window = appWindow else { return }
        if probe.window !== window { window.addSubview(probe) }
        let now = link.targetTimestamp - start
        var top: UIViewController? = window.rootViewController?.presentedViewController
        var chain: [UIViewController] = top.map { [$0] } ?? []
        while let next = top?.presentedViewController, !next.isBeingDismissed {
            top = next
            chain.append(next)
        }
        for gone in traced.allObjects where !chain.contains(where: { $0 === gone }) { traced.remove(gone) }
        let library = LibraryOpens.installed ? "\(LibraryOpens.count)" : "-"
        probe.accessibilityValue = "eps=\(episodes) shown=\(top == nil ? 0 : 1) phlib=\(library) rm=\(UIAccessibility.isReduceMotionEnabled ? 1 : 0) file="
            + Self.traceURL.path.replacingOccurrences(of: " ", with: "%20")

        guard let presented = top else {
            if let ended = current {
                write(String(format: "t=%.4f ep=%ld gone", now, ended.index))
                current = nil
            }
            return
        }
        let id = ObjectIdentifier(presented)
        if current?.controller != id {
            if let ended = current { write(String(format: "t=%.4f ep=%ld gone", now, ended.index)) }
            current = nil
            guard !traced.contains(presented) else { return }
            traced.add(presented)
            episodes += 1
            current = Episode(index: episodes, controller: id, began: now)
            let by = presented.presentingViewController.map { String(describing: type(of: $0)) } ?? "-"
            write(String(format: "t=%.4f ep=%ld start vc=%@ by=%@ style=%ld wall=%.3f", now, episodes,
                         String(describing: type(of: presented)).replacingOccurrences(of: " ", with: ""),
                         by.replacingOccurrences(of: " ", with: ""),
                         presented.modalPresentationStyle.rawValue, Date().timeIntervalSince1970))
        }
        guard var episode = current, !episode.settled else { return }
        let sheet = presented.presentationController?.presentedView ?? presented.view
        guard let sheet, sheet.window === window else { return }
        let drawn = Self.drawn(sheet, in: window)
        let keyboard = MobileKeyboardProbe().drawnTop(in: window) ?? window.bounds.maxY
        write(String(format: "t=%.4f ep=%ld top=%.2f a=%.3f kb=%.2f", now, episode.index, drawn.rect.minY, drawn.alpha, keyboard))
        if episode.first == nil {
            episode.first = drawn.rect.minY
            episode.firstAt = now
        } else if abs(drawn.rect.minY - episode.last) < 0.25, abs(drawn.alpha - episode.lastAlpha) < 0.005,
                  abs(keyboard - (episode.keyboard.last ?? keyboard)) < 0.25 {
            episode.still += 1
        } else {
            episode.still = 0
        }
        episode.last = drawn.rect.minY
        episode.lastAlpha = drawn.alpha
        episode.tops.append(drawn.rect.minY)
        episode.alphas.append(drawn.alpha)
        episode.keyboard.append(keyboard)
        if episode.still >= Self.stillFrames {
            episode.settled = true
            let rest = drawn.rect.minY
            let moved = episode.tops.filter { abs($0 - rest) > 1 }.count
            let fade = episode.alphas.filter { $0 < 0.99 }.count
            var keyboardMoves = 0
            for (before, after) in zip(episode.keyboard, episode.keyboard.dropFirst()) where abs(after - before) > 0.25 {
                keyboardMoves += 1
            }
            write(String(format: "t=%.4f ep=%ld settled first=%.2f rest=%.2f moved=%ld fade=%ld frames=%ld kb0=%.2f kb1=%.2f kbmoved=%ld win=%.0f lag=%.3f",
                         now, episode.index, episode.first ?? rest, rest, moved, fade, episode.tops.count,
                         episode.keyboard.first ?? keyboard, keyboard, keyboardMoves, window.bounds.height,
                         (episode.firstAt ?? now) - episode.began))
        }
        current = episode
    }

    /// A view's frame in `window` and its opacity as drawn this frame: presentation layers all the way up.
    private static func drawn(_ view: UIView, in window: UIWindow) -> (rect: CGRect, alpha: Float) {
        var layer: CALayer? = view.layer
        var rect = (view.layer.presentation() ?? view.layer).bounds
        var alpha: Float = 1
        while let current = layer, current !== window.layer {
            let p = current.presentation() ?? current
            alpha *= p.opacity
            guard let superlayer = current.superlayer else { break }
            rect = p.convert(rect, to: superlayer.presentation() ?? superlayer)
            layer = superlayer
        }
        return (rect, alpha)
    }

    /// Main-thread calls to `+[PHPhotoLibrary _sharedPhotoLibrary]`, the open the system photos picker makes as
    /// soon as its view's body runs (LazyPhotosPickerTests counts it the same way).
    enum LibraryOpens {
        nonisolated(unsafe) static var count = 0
        static let installed: Bool = {
            let selector = NSSelectorFromString("_sharedPhotoLibrary")
            guard let method = class_getClassMethod(PHPhotoLibrary.self, selector) else { return false }
            typealias Original = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let counting: @convention(block) (AnyClass) -> Unmanaged<AnyObject>? = { cls in
                if Thread.isMainThread { count += 1 }
                return original(cls, selector)
            }
            method_setImplementation(method, imp_implementationWithBlock(counting))
            return true
        }()
    }
}
/// The trace's touch lines: each touch as it begins and as it lifts (or is called off), after the app dispatched it,
/// with the views it hit (innermost first) and its gesture recognizers' states. PhotoLibraryOneTapUITests times a
/// menu row's tap from these: on iOS 27.2 a styled glass menu's row took the touch and lifted with no recognizer
/// left on it, and the menu stayed open (T121).
///
///     t=20.5200 touch began at=137,809 view=UIStackView<_UIContextMenuCellContentView<_UIContextMenuCell grs=[...]
///     t=20.5772 touch ended at=137,809 view=_UIContextMenuView<_UIContextMenuPlatterTransitionView<... grs=[]
@MainActor enum SheetTouchTrace {
    static var sink: ((String) -> Void)?

    static func install(_ sink: @escaping (String) -> Void) {
        guard self.sink == nil else { return }
        self.sink = sink
        guard let original = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:))),
              let traced = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.cmuxSheetTrace_sendEvent(_:)))
        else { return }
        method_exchangeImplementations(original, traced)
    }

    static func describe(_ event: UIEvent) {
        guard let sink, event.type == .touches, let touches = event.allTouches else { return }
        for touch in touches {
            let phase: String
            switch touch.phase {
            case .began: phase = "began"
            case .ended: phase = "ended"
            case .cancelled: phase = "cancelled"
            default: continue
            }
            var views: [String] = []
            var view = touch.view
            while let current = view, views.count < 6 {
                views.append(String(String(describing: type(of: current)).prefix(60)))
                view = current.superview
            }
            let recognizers = (touch.gestureRecognizers ?? []).map { recognizer in
                let state = ["possible", "began", "changed", "ended", "cancelled", "failed"][min(recognizer.state.rawValue, 5)]
                return "\(type(of: recognizer))(\(state))"
            }
            let at = touch.location(in: nil)
            sink("touch \(phase) at=\(Int(at.x)),\(Int(at.y)) view=\(views.joined(separator: "<")) grs=[\(recognizers.joined(separator: " "))]")
        }
    }
}

extension UIApplication {
    /// Swapped with `sendEvent(_:)` by ``SheetTouchTrace/install(_:)``: dispatches the event, then traces its touches.
    @objc dynamic func cmuxSheetTrace_sendEvent(_ event: UIEvent) {
        cmuxSheetTrace_sendEvent(event)
        MainActor.assumeIsolated { SheetTouchTrace.describe(event) }
    }
}
#endif
