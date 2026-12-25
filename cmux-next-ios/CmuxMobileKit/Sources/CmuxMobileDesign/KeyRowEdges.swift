import CoreGraphics
import Foundation
#if os(iOS)
import SwiftUI
#endif

/// The leading fade of a key row above the keyboard (the terminal's dock row and a streamed
/// browser page's key bar), classic cmux iOS's (`AccessoryEdgeFadeScrollView`, #11271):
/// over the scroller's first `width` points keys dissolve as they slide out. Invisible at
/// rest, it ramps in with the first points of scroll and is full once the row has scrolled a
/// whole band.
public struct KeyRowFade: Sendable {
    /// The band, and the scroll over which the fade ramps in (about one key).
    public static let width: CGFloat = 24

    public init() {}

    /// Opacity of a key at the scroller's leading edge after `scrolled`
    /// points: 1 at rest and in the rubber band, 0 from `width` on.
    public func leadingEdgeAlpha(scrolled: CGFloat) -> Double {
        Double(1 - min(1, max(0, scrolled / Self.width)))
    }

    /// The band's width in a scroller `viewportWidth` wide: never more than
    /// the scroller itself.
    public func bandWidth(viewportWidth: CGFloat) -> CGFloat {
        max(0, min(Self.width, viewportWidth))
    }

    /// The scroll the fade follows for a raw distance scrolled past an edge: the distance as is
    /// (classic's: the gap before the first key is a content inset, so the rest offset is
    /// negative and the fade begins only once a key reaches the edge), on a half-point grid,
    /// and no more than the band: past it the fade no longer changes, so the row stops updating.
    public func tracked(distance: CGFloat) -> CGFloat {
        min(Self.width, max(0, (distance * 2).rounded() / 2))
    }

    /// How far the last key's trailing edge lies past the scroller's trailing edge: the
    /// trailing counterpart of the content offset, so the mirrored fade begins only once the
    /// last key reaches the edge, as the leading one does with the first key (the trailing
    /// content inset is a gap, as the leading one is: at the row's end this is minus that gap).
    ///
    /// `contentWidth` is `ScrollGeometry.contentSize`'s, which counts the content margins
    /// (`margins`, leading plus trailing), and `offset` its raw content offset (minus the leading
    /// margin at rest). Without taking the margins off, a 34 pt side inset left the band fully on
    /// at the row's end (iPhone 17 Pro capture, 2026-12-04: the last key dimmed into Hide Keyboard).
    public func trailingDistance(contentWidth: CGFloat, containerWidth: CGFloat, offset: CGFloat, margins: CGFloat) -> CGFloat {
        contentWidth - margins - containerWidth - offset
    }
}

/// A key row's sizes the terminal's dock row and the browser's key bar share.
public enum KeyRowMetrics {
    /// Space a key row's scroller leaves above and below its keys for the glass's lift on
    /// touch, which the scroller would otherwise clip.
    public static let liftRoom: CGFloat = 8
}

/// Which keys of a key row's scroller are really on screen (the terminal's dock row and the
/// browser's key bar).
///
/// The terminal's scroller passes beside the pinned keyboard key, joystick and compose
/// key; the browser's beside Hide Keyboard. A key scrolled under them is clipped from view, but its
/// accessibility frame stays where it was: activating "Left Arrow" by its
/// frame landed on ctrl. An activation lands on the frame's center, so a key
/// whose center is outside the row's visible bounds is hidden from
/// accessibility and offered as an action on the row instead. A key cut at
/// an edge but with its center showing stays (tapping its center hits it).
public struct KeyBarClipping: Sendable {
    public init() {}

    /// Whether `key`'s activation point (its center) is inside `visible`,
    /// the scroll view's visible bounds in the same coordinate space.
    public func isActivatable(_ key: CGRect, in visible: CGRect?) -> Bool {
        guard let visible else { return true }
        guard visible.width > 0, key.width > 0 else { return false }
        return key.midX > visible.minX && key.midX < visible.maxX
    }

    /// Whether all of `key` is inside `visible`. At rest the row shows only
    /// whole keys: a key the edge cuts is not drawn (no sliver, R2-4).
    public func isWhole(_ key: CGRect, in visible: CGRect?) -> Bool {
        guard let visible else { return true }
        return key.minX >= visible.minX - 0.5 && key.maxX <= visible.maxX + 0.5
    }
}

#if os(iOS)
/// A key row scroller's edges, the terminal's dock row's, which Aziz judged right
/// (2026-12-03 and 12-04; the browser's key bar takes the same since its system edges drew
/// dark bands over the page):
///
/// - leading: classic cmux iOS's fade (`KeyRowFade`), keys dissolving over 24 pt, more the
///   farther the row is scrolled and not at all at rest. Classic masked its scroller; here the
///   band is drawn over the keys in the row's `background`, which over a solid backing of that
///   color is the same picture (key x a + background x (1 - a)). A mask over the scroller would
///   also cover the terminal's system Paste control, which draws nothing when it judges itself
///   covered; this band covers only the leading 24 pt. The system edge is hidden there (with no
///   bar at an edge it showed no visible softening, #73967).
/// - trailing: iOS's soft scroll edge effect; or, for a row whose pinned key is at its
///   trailing end (the browser's Hide Keyboard, the terminal's Customize Keys), the same classic
///   fade mirrored, with the system edge hidden as at the leading end, so keys dissolve into
///   that pinned key as they dissolve into the leading pinned keys: full while more keys lie
///   past the edge, none once the row is at its end.
///
/// They need a solid backing of `background` behind the row, in the dark appearance: the soft
/// edge and the bands are drawn toward that color, and over anything else (a light page) they
/// show as bands with hard edges.
struct KeyRowScrollEdges: ViewModifier {
    let background: Color
    /// The keys' height: the bands cover only them, never the lift room above and below.
    let keyHeight: CGFloat
    /// Classic's fade at the trailing edge too (a row with its pinned key there).
    let trailingFade: Bool
    /// How far the row is scrolled past each edge, up to the band (`KeyRowFade.tracked`).
    @State private var edges = Edges()
    @State private var position = ScrollPosition()
    #if DEBUG
    /// The raw distances the edges follow, for `-cmux-mobile-keybar-offset past-N|end-N`.
    @State private var debugDistances = Edges()
    #endif

    struct Edges: Equatable {
        var leading: CGFloat = 0
        var trailing: CGFloat = 0
    }

    func body(content: Content) -> some View {
        let fade = KeyRowFade()
        #if DEBUG
        // UI tests: neither edge drawn, the unfaded reference a capture's fade is read against.
        let hidden = KeyRowDebug.edgesHidden
        #else
        let hidden = false
        #endif
        content
            .scrollPosition($position)
            #if DEBUG
            // UI tests and captures: the row starts scrolled (`-cmux-mobile-keybar-offset`).
            .task {
                guard let start = KeyRowDebug.start else { return }
                try? await Task.sleep(for: .seconds(1))
                await scroll(to: start)
            }
            .onScrollGeometryChange(for: Edges.self) { geometry in
                Edges(leading: geometry.contentOffset.x,
                      trailing: fade.trailingDistance(contentWidth: geometry.contentSize.width,
                                                      containerWidth: geometry.containerSize.width,
                                                      offset: geometry.contentOffset.x,
                                                      margins: geometry.contentInsets.leading + geometry.contentInsets.trailing))
            } action: { _, new in
                debugDistances = new
            }
            #endif
            .onScrollGeometryChange(for: Edges.self) { [trailingFade] geometry in
                // Only the clamped distances: the row updates while a band ramps, not per point.
                let trailing = fade.trailingDistance(contentWidth: geometry.contentSize.width,
                                                     containerWidth: geometry.containerSize.width,
                                                     offset: geometry.contentOffset.x,
                                                     margins: geometry.contentInsets.leading + geometry.contentInsets.trailing)
                return Edges(leading: fade.tracked(distance: geometry.contentOffset.x),
                             trailing: trailingFade ? fade.tracked(distance: trailing) : 0)
            } action: { _, new in
                if new != edges { edges = new }
            }
            .cmuxMobileScrollEdgeEffect(.soft, for: .trailing)
            // The system edge is hidden wherever classic's fade is drawn, so a row with both fades has the
            // same edge at both ends (the terminal's row, Aziz 2026-12-04: "the exact same scroll edge effect").
            .cmuxMobileScrollEdgeEffectHidden(true, for: hidden || trailingFade ? .horizontal : .leading)
            .overlay(alignment: .leading) {
                KeyRowEdgeFade(edge: .leading, alpha: hidden ? 1 : fade.leadingEdgeAlpha(scrolled: edges.leading),
                               background: background, height: keyHeight)
            }
            .overlay(alignment: .trailing) {
                if trailingFade {
                    KeyRowEdgeFade(edge: .trailing, alpha: hidden ? 1 : fade.leadingEdgeAlpha(scrolled: edges.trailing),
                                   background: background, height: keyHeight)
                }
            }
    }

    #if DEBUG
    /// Scrolls to a UI test's start. `past-N` and `end-N` are read back from the geometry and
    /// corrected: `scrollTo(x:)` counts from rest, the edges from the content's origin and end.
    @MainActor
    private func scroll(to start: KeyRowDebug.Start) async {
        switch start {
        case let .offset(x):
            position.scrollTo(x: x)
        case .end:
            position.scrollTo(edge: .trailing)
        case let .pastLeading(points), let .pastTrailing(points):
            let leading = if case .pastLeading = start { true } else { false }
            if !leading {
                // From the end, where the geometry has been read.
                position.scrollTo(edge: .trailing)
                try? await Task.sleep(for: .milliseconds(300))
            }
            // A first guess: rest plus the points, or the end less them.
            var x = leading ? points : max(0, debugDistances.trailing + debugDistances.leading - points)
            for _ in 0..<4 {
                position.scrollTo(x: x)
                try? await Task.sleep(for: .milliseconds(300))
                let error = points - (leading ? debugDistances.leading : debugDistances.trailing)
                if abs(error) < 0.1 { break }
                x += leading ? error : -error
            }
        }
    }
    #endif
}

public extension View {
    /// A key row scroller's edges (`KeyRowScrollEdges`): classic's leading fade in
    /// `background`, iOS's soft edge at the trailing end, or with `trailingFade` classic's
    /// fade there instead (a pinned key at the row's trailing end). Apply to the horizontal
    /// `ScrollView`, over a solid `background` backing in the dark appearance.
    func keyRowScrollEdges(background: Color, keyHeight: CGFloat, trailingFade: Bool = false) -> some View {
        modifier(KeyRowScrollEdges(background: background, keyHeight: keyHeight, trailingFade: trailingFade))
    }
}

/// Classic's fade band, drawn over the scroller's first (or last) 24 pt in the row's
/// background: opaque at the edge by `1 - alpha`, clear at the band's inner end. Only as tall
/// as the keys, so it never covers what shows in the row's lift room.
struct KeyRowEdgeFade: View {
    let edge: HorizontalEdge
    let alpha: Double
    let background: Color
    let height: CGFloat

    var body: some View {
        GeometryReader { proxy in
            LinearGradient(colors: [background.opacity(1 - alpha), background.opacity(0)],
                           startPoint: edge == .leading ? .leading : .trailing,
                           endPoint: edge == .leading ? .trailing : .leading)
                .frame(width: KeyRowFade().bandWidth(viewportWidth: proxy.size.width), height: height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge == .leading ? .leading : .trailing)
        }
        .opacity(alpha < 1 ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

#endif

#if DEBUG
/// UI tests and captures of the terminal's and the browser's key rows:
///
/// - `-cmux-mobile-keybar-offset POINTS`: the row starts scrolled `POINTS` from rest
///   (`ScrollPosition.scrollTo(x:)`); `end`: at its end.
/// - `past-N` and `end-N`: `N` points of keys past the leading edge, or past the trailing edge,
///   mirror images of each other (`past-12` and `end-12` fade the two edges alike).
/// - `-cmux-mobile-keybar-edges hidden`: neither edge drawn (no fade, no system edge), the
///   unfaded reference a capture's fade is read against.
public enum KeyRowDebug {
    public enum Start: Equatable, Sendable {
        case offset(CGFloat)
        case end
        case pastLeading(CGFloat)
        case pastTrailing(CGFloat)
    }

    public static let start: Start? = parse(ProcessInfo.processInfo.arguments)
    public static let edgesHidden: Bool = hidesEdges(ProcessInfo.processInfo.arguments)

    public static func parse(_ arguments: [String]) -> Start? {
        guard let index = arguments.firstIndex(of: "-cmux-mobile-keybar-offset"), index + 1 < arguments.count else { return nil }
        let value = arguments[index + 1]
        if value == "end" { return .end }
        if value.hasPrefix("past-") { return Double(value.dropFirst(5)).map { Start.pastLeading(CGFloat($0)) } }
        if value.hasPrefix("end-") { return Double(value.dropFirst(4)).map { Start.pastTrailing(CGFloat($0)) } }
        return Double(value).map { Start.offset(CGFloat($0)) }
    }

    public static func hidesEdges(_ arguments: [String]) -> Bool {
        guard let index = arguments.firstIndex(of: "-cmux-mobile-keybar-edges"), index + 1 < arguments.count else { return false }
        return arguments[index + 1] == "hidden"
    }
}
#endif
