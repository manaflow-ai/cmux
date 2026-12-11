public import Foundation

/// Where the phone's screen sits inside the iPhone Mirroring window, and how device points map onto it.
/// The mirrored screen is the phone's screen scaled to the window: iPhone Mirroring 2.0 (macOS 27) draws
/// it as an opaque rounded rectangle 8 points in from the window's sides and bottom and 38 points down from
/// its top (the hidden title bar), 337 x 732 points in a 353 x 778 window for a 440 x 956 point phone
/// (measured 2026-12-10). Window points are top-left of the window, as the helper posts them.
public struct MirroringGeometry: Sendable, Hashable {
    /// The phone's screen in window points.
    public var content: PhoneRect
    /// The phone's screen in device points.
    public var device: PhonePoint

    public init(content: PhoneRect, device: PhonePoint) {
        self.content = content
        self.device = device
    }

    /// The default insets of the mirrored screen in its window (left, top, right, bottom).
    public static let insets = (left: 8.0, top: 38.0, right: 8.0, bottom: 8.0)

    /// The geometry of a `window`-sized iPhone Mirroring window. `opaque`: the window's opaque pixels in
    /// window points (the helper measures them from a capture), used when they look like a phone screen
    /// (inside the window, smaller than it, portrait or landscape); else the default insets. `known`: the
    /// phone's screen in points when the app knows it; kept when its shape matches the mirrored one (within
    /// 3%, either orientation), else the mirrored screen's own size stands in (1 device point = 1 window point).
    public static func of(window: PhonePoint, opaque: PhoneRect?, known: PhonePoint?) -> MirroringGeometry {
        let content = opaque.flatMap { plausible($0, in: window) } ?? PhoneRect(
            x: insets.left, y: insets.top,
            width: max(1, window.x - insets.left - insets.right), height: max(1, window.y - insets.top - insets.bottom))
        return MirroringGeometry(content: content, device: deviceSize(content: content, known: known))
    }

    /// `opaque` when it is a phone screen inside the window, not the whole window (a window with no
    /// transparency gives no information).
    static func plausible(_ opaque: PhoneRect, in window: PhonePoint) -> PhoneRect? {
        guard opaque.width >= 40, opaque.height >= 40, opaque.x >= 0, opaque.y >= 0,
              opaque.x + opaque.width <= window.x + 0.5, opaque.y + opaque.height <= window.y + 0.5 else { return nil }
        let whole = opaque.width >= window.x - 1 && opaque.height >= window.y - 1
        return whole ? nil : opaque
    }

    /// The device size for a mirrored screen of `content`'s shape (see ``of(window:opaque:known:)``).
    static func deviceSize(content: PhoneRect, known: PhonePoint?) -> PhonePoint {
        let mirrored = content.width / content.height
        if let known, known.x > 0, known.y > 0 {
            for candidate in [known, PhonePoint(x: known.y, y: known.x)] where abs(candidate.x / candidate.y - mirrored) / mirrored <= 0.03 {
                return candidate
            }
        }
        return PhonePoint(x: content.width, y: content.height)
    }

    /// Window points per device point, horizontally and vertically.
    public var scale: PhonePoint { PhonePoint(x: content.width / device.x, y: content.height / device.y) }

    /// The window point of device point `point`; throws ``PhoneError/outsideScreen`` off the screen.
    public func windowPoint(_ point: PhonePoint) throws -> PhonePoint {
        guard point.x >= 0, point.y >= 0, point.x <= device.x, point.y <= device.y else { throw PhoneError.outsideScreen }
        return PhonePoint(x: content.x + point.x * scale.x, y: content.y + point.y * scale.y)
    }

    /// The device point under window point `point`; nil outside the mirrored screen.
    public func devicePoint(_ point: PhonePoint) -> PhonePoint? {
        let x = (point.x - content.x) / scale.x, y = (point.y - content.y) / scale.y
        guard x >= 0, y >= 0, x <= device.x, y <= device.y else { return nil }
        return PhonePoint(x: x, y: y)
    }
}
