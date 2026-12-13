#if canImport(CoreGraphics)
public import CoreGraphics
#else
public import Foundation  // Linux: Foundation declares CGFloat, CGPoint, CGSize and CGRect
#endif

/// Where the vertical scroll indicator of a scroll view runs when chrome sits over it and a
/// composer or dock under it (T28, Aziz 2026-12-04: "Scrollbar (aka scroll thumb) doesn't go all
/// the way to the bottom of composer area (maybe at top too?) i.e. the defined edges are too big at
/// baseline"): from the chrome's bottom edge to the composer's top edge, as Messages and ChatGPT
/// draw it. UIKit keeps its own few points between the thumb and the ends of that track.
///
/// The content's insets are its own: the gap the last row keeps above the composer, room held
/// under the last row while rows settle, a pinned terminal grid's letterbox, the spacing under a
/// header. None of that moves the indicator. Each surface sets these insets in the same layout pass
/// as its content insets (inside the keyboard's or the composer's animation), with
/// `automaticallyAdjustsScrollIndicatorInsets` off so the safe area is never added on top.
public struct ScrollIndicatorEdges {
    public init() {}
    /// The vertical indicator's top and bottom insets for a scroll view whose frame spans
    /// `scrollMinY`...`scrollMaxY`, under chrome that ends at `chromeBottom` and over a composer
    /// whose top edge is at `composerTop`, all in one coordinate space (the scroll view's
    /// superview's).
    public static func insets(scrollMinY: CGFloat, scrollMaxY: CGFloat, chromeBottom: CGFloat,
                              composerTop: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
        (max(0, chromeBottom - scrollMinY), max(0, scrollMaxY - composerTop))
    }
}

/// Measures the rule frame by frame (the DEBUG keyboard pin trace with
/// `-cmux-mobile-scroll-indicator-probe`, ComposerScrollIndicatorUITests). In a frame where the
/// content rests at its bottom, the gap is the composer's top edge less the thumb's bottom edge; at
/// its top, the thumb's top edge less the chrome's bottom edge. Both as drawn. A thumb that lags
/// the composer through a keyboard or composer animation shows as a gap that differs from the
/// resting one.
public struct ScrollIndicatorEdgeMeter: Sendable, Equatable {
    /// Frames judged at the content's bottom, and the lowest and highest gap among them.
    public private(set) var bottomFrames = 0
    public private(set) var bottomLow: CGFloat = .infinity
    public private(set) var bottomHigh: CGFloat = -.infinity
    /// Frames judged at the content's top, and the lowest and highest gap among them.
    public private(set) var topFrames = 0
    public private(set) var topLow: CGFloat = .infinity
    public private(set) var topHigh: CGFloat = -.infinity
    /// The latest frames whose gap differs from the one before by more than `step`:
    /// `t:b<gap>` or `t:t<gap>`.
    public private(set) var log: [String] = []
    private var lastBottom: CGFloat?
    private var lastTop: CGFloat?

    /// How far a gap may change from one judged frame to the next before the log notes it.
    public static let step: CGFloat = 0.5

    public init() {}

    /// One drawn frame of a scroll view that has more content than it shows and a visible thumb.
    /// - Parameters:
    ///   - thumbMinY: the thumb's top edge on screen.
    ///   - thumbMaxY: the thumb's bottom edge on screen.
    ///   - chromeBottom: the chrome's bottom edge on screen.
    ///   - composerTop: the composer's top edge on screen.
    ///   - atTop: the content rests at its top (no rubber band).
    ///   - atBottom: the content rests at its bottom (no rubber band).
    public mutating func add(time: Double, thumbMinY: CGFloat, thumbMaxY: CGFloat, chromeBottom: CGFloat,
                             composerTop: CGFloat, atTop: Bool, atBottom: Bool) {
        if atBottom {
            let gap = composerTop - thumbMaxY
            bottomFrames += 1
            bottomLow = min(bottomLow, gap)
            bottomHigh = max(bottomHigh, gap)
            if let last = lastBottom, abs(gap - last) > Self.step { note(time, "b", gap) }
            lastBottom = gap
        }
        if atTop {
            let gap = thumbMinY - chromeBottom
            topFrames += 1
            topLow = min(topLow, gap)
            topHigh = max(topHigh, gap)
            if let last = lastTop, abs(gap - last) > Self.step { note(time, "t", gap) }
            lastTop = gap
        }
    }

    private mutating func note(_ time: Double, _ edge: String, _ gap: CGFloat) {
        log.append("\((time * 100).rounded() / 100):\(edge)\((gap * 10).rounded() / 10)")
        if log.count > 8 { log.removeFirst(log.count - 8) }
    }

    /// `ibf=<frames> ibl=<low> ibh=<high> itf=… itl=… itx=… iglog=…`, the probe's summary.
    public var summary: String {
        func number(_ value: CGFloat) -> String {
            value.isFinite ? "\((value * 100).rounded() / 100)" : "-"
        }
        return "ibf=\(bottomFrames) ibl=\(number(bottomLow)) ibh=\(number(bottomHigh)) "
            + "itf=\(topFrames) itl=\(number(topLow)) itx=\(number(topHigh)) "
            + "iglog=\(log.isEmpty ? "-" : log.joined(separator: ","))"
    }
}

#if canImport(UIKit)
public import UIKit

/// A surface with a scroll view under chrome and over a composer or dock: where its vertical
/// scroll indicator should run (`ScrollIndicatorEdges`). The DEBUG scroll indicator probe measures
/// the thumb UIKit draws against these edges.
@MainActor
public protocol ScrollIndicatorEdgesSource: AnyObject {
    /// The scroll view whose indicator runs between the edges (a reply thread's while one is open).
    var indicatorScrollView: UIScrollView? { get }
    /// The chrome's bottom edge and the composer's top edge as drawn this frame, in `window`'s
    /// coordinates; nil when either is not on screen.
    func indicatorEdges(in window: UIWindow) -> (chromeBottom: CGFloat, composerTop: CGFloat)?
}

public extension UIScrollView {
    /// Runs the vertical scroll indicator from `chromeBottom` to `composerTop` (this scroll view's
    /// superview's coordinates), and nothing else: the safe area UIKit would add on its own is off,
    /// its sides kept by hand (landscape's sensor housing). Set in every layout pass beside the
    /// content insets, so the thumb moves in the same animation as the composer. `sides`: the left
    /// and right insets when the scroll view's safe area does not carry them (a workspace tab's
    /// side insets, iPhone Duo's vertical bar); nil keeps the safe area's.
    func runVerticalIndicator(chromeBottom: CGFloat, composerTop: CGFloat,
                              sides: (left: CGFloat, right: CGFloat)? = nil) {
        if automaticallyAdjustsScrollIndicatorInsets { automaticallyAdjustsScrollIndicatorInsets = false }
        let edges = ScrollIndicatorEdges.insets(scrollMinY: frame.minY, scrollMaxY: frame.maxY,
                                                chromeBottom: chromeBottom, composerTop: composerTop)
        let insets = UIEdgeInsets(top: edges.top, left: sides?.left ?? safeAreaInsets.left, bottom: edges.bottom,
                                  right: sides?.right ?? safeAreaInsets.right)
        if verticalScrollIndicatorInsets != insets { verticalScrollIndicatorInsets = insets }
    }
}
#endif
