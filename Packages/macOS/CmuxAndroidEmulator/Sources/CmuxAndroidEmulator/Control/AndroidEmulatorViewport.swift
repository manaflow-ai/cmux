import CoreGraphics

/// Aspect-fit geometry between a pane and the device display.
/// View coordinates use a top-left origin (flipped AppKit / SwiftUI space).
public struct AndroidEmulatorViewport: Sendable, Equatable {
    public var deviceSize: CGSize
    public var viewSize: CGSize

    public init(deviceSize: CGSize, viewSize: CGSize) {
        self.deviceSize = deviceSize
        self.viewSize = viewSize
    }

    public var scale: CGFloat {
        guard deviceSize.width > 0, deviceSize.height > 0 else { return 0 }
        return min(viewSize.width / deviceSize.width, viewSize.height / deviceSize.height)
    }

    /// The rectangle, in view coordinates, where the display is drawn.
    public var displayRect: CGRect {
        let size = CGSize(width: deviceSize.width * scale, height: deviceSize.height * scale)
        return CGRect(
            x: (viewSize.width - size.width) / 2,
            y: (viewSize.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    /// Device pixel under a view point, or nil outside the display.
    public func devicePoint(forViewPoint point: CGPoint, clamp: Bool = false) -> CGPoint? {
        let rect = displayRect
        guard scale > 0 else { return nil }
        var x = (point.x - rect.minX) / scale
        var y = (point.y - rect.minY) / scale
        if clamp {
            x = min(max(0, x), deviceSize.width - 1)
            y = min(max(0, y), deviceSize.height - 1)
        }
        guard x >= 0, y >= 0, x < deviceSize.width, y < deviceSize.height else { return nil }
        return CGPoint(x: x.rounded(.down), y: y.rounded(.down))
    }

    /// Frame size to request from the emulator so it matches the drawn pixels.
    public func streamPixelSize(backingScale: CGFloat) -> CGSize {
        let rect = displayRect
        return CGSize(width: max(1, (rect.width * backingScale).rounded()), height: max(1, (rect.height * backingScale).rounded()))
    }
}
