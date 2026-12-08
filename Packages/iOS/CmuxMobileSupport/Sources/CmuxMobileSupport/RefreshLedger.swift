#if canImport(UIKit)
import Foundation
import ObjectiveC
import UIKit

/// What the app's pulls to refresh did, for UI tests (DEBUG builds launched with
/// `CMUX_MOBILE_REFRESH_LEDGER=1`; nothing in Release). A simulator plays no haptics, so a test
/// can't feel the arm haptic: it reads this instead, as the accessibility value of one element on
/// the key window, `refresh.ledger`:
///
/// `began=N ended=N coalesced=N armed=N impacts=N lastShownMs=N shortestShownMs=N`
///
/// - `began`, `ended`, `coalesced`: refreshes ``RefreshPacer`` started, finished, and pulls it folded
///   into a running one.
/// - `armed`: arm haptics the app's own wheel (`ListPullToRefresh`) played.
/// - `impacts`: every `UIImpactFeedbackGenerator` impact in the app, the system's own included (the
///   `UIRefreshControl` behind SwiftUI's `.refreshable` and the Feed plays its arm haptic itself). One
///   impact counts once, however many of UIKit's impact methods it passes through.
/// - `lastShownMs`, `shortestShownMs`: how long the last refresh, and the shortest one, ran, from its
///   start to its end (the wheel shown turning; -1 before the first).
/// - `lastTurnMs`: how long the app's own wheel (`ListPullToRefresh`) last turned, from the pull arming
///   it to the moment it starts to shrink away (its pacing plus the rows' rest in the slot; -1 before).
/// - `wheelFrames`, `overlapFrames`, `minClearance`: frames drawn while that wheel turned or shrank away,
///   how many of them had the wheel over the first row or header on screen, and the least gap seen from
///   the wheel's bottom down to that row, in points (negative: over it; 999 before the first frame).
/// - `trace`, last: the wheel's own steps (the finger lifting, the slot opening or closing, a slide's
///   first frames and anything else that moved the list under it), `;`-separated, the last 60, so a
///   failing run says what the list did without a debugger.
@MainActor
public struct RefreshLedger {
    public init() {}
    /// Turns the readout on (once; a no-op outside DEBUG or without the launch setting).
    public static func activate() {
        #if DEBUG
        guard isOn, !activated else { return }
        activated = true
        ImpactCounter.install()
        install()
        // The first screen with a refresh can come before the app's window is key.
        _ = NotificationCenter.default.addObserver(forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { install() }
        }
        #endif
    }

    /// The app's own wheel played its arm haptic.
    public static func armed() {
        #if DEBUG
        guard isOn else { return }
        state.armed += 1
        install()
        #endif
    }

    /// Whether a wheel should report its frames (``wheelFrame(clearance:)``): the readout is on.
    public static var isWatching: Bool {
        #if DEBUG
        isOn
        #else
        false
        #endif
    }

    /// One frame of the app's own wheel turning or shrinking away: `clearance` is the gap from its
    /// bottom down to the first row or header on screen (negative: drawn over it).
    public static func wheelFrame(clearance: Double) {
        #if DEBUG
        guard isOn else { return }
        state.wheelFrames += 1
        if clearance < -0.5 { state.overlapFrames += 1 }
        state.minClearance = min(state.minClearance, clearance)
        #endif
    }

    /// One step of the app's own wheel for the readout's `trace` (no spaces in `step`).
    public static func trace(_ step: @autoclosure () -> String) {
        #if DEBUG
        guard isOn else { return }
        state.trace.append(step())
        if state.trace.count > 60 { state.trace.removeFirst(state.trace.count - 60) }
        #endif
    }

    /// The app's own wheel stopped turning after `seconds`.
    public static func turned(seconds: Double) {
        #if DEBUG
        guard isOn else { return }
        state.lastTurnMs = Int((seconds * 1_000).rounded())
        #endif
    }

    static func began() {
        #if DEBUG
        guard isOn else { return }
        state.began += 1
        install()
        #endif
    }

    static func ended(shown: Duration) {
        #if DEBUG
        guard isOn else { return }
        let parts = shown.components
        let ms = Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000)
        state.ended += 1
        state.lastShownMs = ms
        state.shortestShownMs = state.shortestShownMs < 0 ? ms : min(state.shortestShownMs, ms)
        #endif
    }

    static func coalesced() {
        #if DEBUG
        guard isOn else { return }
        state.coalesced += 1
        #endif
    }

    #if DEBUG
    struct State {
        var began = 0
        var ended = 0
        var coalesced = 0
        var armed = 0
        var lastShownMs = -1
        var shortestShownMs = -1
        var lastTurnMs = -1
        var wheelFrames = 0
        var overlapFrames = 0
        var minClearance: Double = 999
        var trace: [String] = []
    }

    static let isOn = ProcessInfo.processInfo.environment["CMUX_MOBILE_REFRESH_LEDGER"] == "1"
    private static var activated = false
    static var state = State()

    static var readout: String {
        "began=\(state.began) ended=\(state.ended) coalesced=\(state.coalesced) armed=\(state.armed) "
            + "impacts=\(ImpactCounter.count) lastShownMs=\(state.lastShownMs) shortestShownMs=\(state.shortestShownMs) "
            + "lastTurnMs=\(state.lastTurnMs) wheelFrames=\(state.wheelFrames) overlapFrames=\(state.overlapFrames) "
            + "minClearance=\(Int(state.minClearance.rounded(.down))) trace=\(state.trace.joined(separator: ";"))"
    }

    /// Puts the readout on the key window (again, if the window changed).
    private static func install() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first,
              !window.subviews.contains(where: { $0 is Probe }) else { return }
        window.addSubview(Probe(frame: CGRect(x: 0, y: 0, width: 2, height: 2)))
    }

    /// The readout's element: no touches, nothing drawn.
    private final class Probe: UIView {
        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            accessibilityIdentifier = "refresh.ledger"
            accessibilityLabel = "Refresh ledger"
            accessibilityTraits = .staticText
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override var accessibilityValue: String? {
            get { RefreshLedger.readout }
            set {}
        }
    }
    #endif
}

#if DEBUG
/// Counts `UIImpactFeedbackGenerator` impacts by exchanging its impact methods for counting ones
/// (installed only with the ledger on). UIKit's own callers use its private entry points, so those
/// are counted too, each only where its type encoding matches the counting method's; an impact that
/// passes through several of them counts once (`depth`).
@MainActor
struct ImpactCounter {
    package init() {}
    static var count = 0
    private static var depth = 0

    static func install() {
        // UIKit's method, and the counting method that stands in for it.
        let pairs = [
            ("impactOccurred", "cmuxLedger_impactOccurred"),
            ("impactOccurredWithIntensity:", "cmuxLedger_impactOccurredWithIntensity:"),
            ("impactOccurredAtLocation:", "cmuxLedger_impactOccurredAt:"),
            ("impactOccurredWithIntensity:atLocation:", "cmuxLedger_impactOccurredWithIntensity:at:"),
            ("_impactOccurredWithIntensity:", "cmuxLedger_privateImpactOccurredWithIntensity:"),
            ("_impactOccurredWithIntensity:atLocation:", "cmuxLedger_privateImpactOccurredWithIntensity:at:"),
            ("__impactOccurredWithIntensity:atLocation:", "cmuxLedger_innerImpactOccurredWithIntensity:at:"),
        ]
        let cls: AnyClass = UIImpactFeedbackGenerator.self
        for (name, counting) in pairs {
            guard let original = class_getInstanceMethod(cls, NSSelectorFromString(name)),
                  let replacement = class_getInstanceMethod(cls, NSSelectorFromString(counting)),
                  let originalTypes = method_getTypeEncoding(original),
                  let replacementTypes = method_getTypeEncoding(replacement),
                  String(cString: originalTypes) == String(cString: replacementTypes) else { continue }
            method_exchangeImplementations(original, replacement)
        }
    }

    /// Runs `call` (the original method) as one impact.
    static func counting(_ call: () -> Void) {
        if depth == 0 { count += 1 }
        depth += 1
        defer { depth -= 1 }
        call()
    }
}

/// The counting methods. After the exchange each one's name runs UIKit's original.
extension UIImpactFeedbackGenerator {
    @objc(cmuxLedger_impactOccurred) dynamic func cmuxLedger_impactOccurred() {
        ImpactCounter.counting { cmuxLedger_impactOccurred() }
    }

    @objc(cmuxLedger_impactOccurredWithIntensity:) dynamic func cmuxLedger_impactOccurred(withIntensity intensity: CGFloat) {
        ImpactCounter.counting { cmuxLedger_impactOccurred(withIntensity: intensity) }
    }

    @objc(cmuxLedger_impactOccurredAt:) dynamic func cmuxLedger_impactOccurred(at location: CGPoint) {
        ImpactCounter.counting { cmuxLedger_impactOccurred(at: location) }
    }

    @objc(cmuxLedger_impactOccurredWithIntensity:at:) dynamic func cmuxLedger_impactOccurred(withIntensity intensity: CGFloat, at location: CGPoint) {
        ImpactCounter.counting { cmuxLedger_impactOccurred(withIntensity: intensity, at: location) }
    }

    @objc(cmuxLedger_privateImpactOccurredWithIntensity:) dynamic func cmuxLedger_privateImpactOccurred(withIntensity intensity: CGFloat) {
        ImpactCounter.counting { cmuxLedger_privateImpactOccurred(withIntensity: intensity) }
    }

    @objc(cmuxLedger_privateImpactOccurredWithIntensity:at:) dynamic func cmuxLedger_privateImpactOccurred(withIntensity intensity: CGFloat, at location: CGPoint) {
        ImpactCounter.counting { cmuxLedger_privateImpactOccurred(withIntensity: intensity, at: location) }
    }

    @objc(cmuxLedger_innerImpactOccurredWithIntensity:at:) dynamic func cmuxLedger_innerImpactOccurred(withIntensity intensity: CGFloat, at location: CGPoint) {
        ImpactCounter.counting { cmuxLedger_innerImpactOccurred(withIntensity: intensity, at: location) }
    }
}
#endif
#else
/// Platforms without UIKit have no readout.
@MainActor
public struct RefreshLedger {
    public init() {}
    public static func activate() {}
    public static func armed() {}
    public static var isWatching: Bool { false }
    public static func wheelFrame(clearance: Double) {}
    public static func turned(seconds: Double) {}
    public static func trace(_ step: @autoclosure () -> String) {}
    static func began() {}
    static func ended(shown: Duration) {}
    static func coalesced() {}
}
#endif
