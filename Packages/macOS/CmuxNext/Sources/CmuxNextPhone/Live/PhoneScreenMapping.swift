public import CoreGraphics

/// Where a phone screen is drawn inside a tab (aspect fit, centered) and how
/// a point in the tab's AppKit coordinates (bottom-left origin) maps onto it.
/// The geometry is `cmux-phone-core`'s (ops `drawn_rect`, `normalized_view_point`, `device_point`).
public struct PhoneScreenMapping: Sendable, Hashable {
    /// The phone screen in points.
    public let screen: CGSize
    /// The view the screen is drawn into.
    public let view: CGSize

    public init(screen: CGSize, view: CGSize) {
        self.screen = screen
        self.view = view
    }

    private var sizes: [String: Any] {
        ["screen": [Double(screen.width), Double(screen.height)], "view": [Double(view.width), Double(view.height)]]
    }

    /// The rectangle the screen fills inside the view.
    public var drawnRect: CGRect {
        guard let rect = try? PhoneRules.decode(PhoneRect.self, "rect", "drawn_rect", sizes, what: "the screen rectangle") else {
            return .zero
        }
        return CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    /// `viewPoint` as 0...1 screen coordinates with a top-left origin; nil outside the screen.
    public func normalized(viewPoint: CGPoint) -> CGPoint? {
        point("normalized_view_point", viewPoint).map { CGPoint(x: $0[0], y: $0[1]) }
    }

    /// `viewPoint` in phone points (what ``PhoneInput/tap(_:)`` takes); nil outside the screen.
    public func devicePoint(viewPoint: CGPoint) -> PhonePoint? {
        point("device_point", viewPoint).map { PhonePoint(x: $0[0], y: $0[1]) }
    }

    private func point(_ op: String, _ viewPoint: CGPoint) -> [Double]? {
        var fields = sizes
        fields["point"] = [Double(viewPoint.x), Double(viewPoint.y)]
        guard let point = try? PhoneRules.decode([Double]?.self, "point", op, fields, what: "the screen point"),
              point.count == 2 else { return nil }
        return point
    }
}

/// One finger on a live simulator: a finger that goes down in the screen's bottom band (the home
/// indicator's strip, where nothing else takes a touch) goes down on its very edge, where iOS starts its
/// swipe up (home, unlock, the App Switcher when held); a pointer rarely lands on the last row by itself.
/// The whole touch moves by the same amount, so a click there stays a tap on the edge instead of a short
/// flick up from it, and a drag up from it is the swipe. Only for live simulators: a still frame's tap
/// becomes a swipe past its slop if its start moved alone.
public struct PhoneEdgeSnap: Sendable {
    /// How far up from the edge the bottom band reaches, as a fraction of the screen's height: the home
    /// indicator's strip (34 of 874 pt on an iPhone 17 Pro), which holds no app controls. 3% (16 window points
    /// at the default size) was too thin to hit with a mouse (2026-12-10 capture).
    public static let band = 0.039
    private var lift = 0.0

    public init() {}

    /// `point` (normalized 0...1) for `phase`, moved as this finger's first point was.
    public mutating func apply(_ phase: PhoneTouch.Phase, _ point: CGPoint) -> CGPoint {
        if phase == .began { lift = point.y >= 1 - Self.band ? 1 - point.y : 0 }
        let moved = CGPoint(x: point.x, y: min(point.y + lift, 1))
        if phase == .ended { lift = 0 }
        return moved
    }
}
