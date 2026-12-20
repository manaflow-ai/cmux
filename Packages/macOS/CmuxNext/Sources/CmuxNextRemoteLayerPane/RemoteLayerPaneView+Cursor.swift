import AppKit
import CmuxRemoteLayerWire

extension RemoteLayerPaneView {
    static func cursor(for message: RemoteLayerMessage.Cursor) -> NSCursor {
        switch RemoteLayerCursorName(rawValue: message.name) ?? .arrow {
        case .arrow: return .arrow
        case .iBeam: return .iBeam
        case .pointingHand: return .pointingHand
        case .openHand: return .openHand
        case .closedHand: return .closedHand
        case .crosshair: return .crosshair
        case .resizeLeftRight: return .resizeLeftRight
        case .resizeUpDown: return .resizeUpDown
        case .operationNotAllowed: return .operationNotAllowed
        case .dragCopy: return .dragCopy
        case .dragLink: return .dragLink
        case .contextualMenu: return .contextualMenu
        case .iBeamVertical: return .iBeamCursorForVerticalLayout
        case .disappearingItem: return .disappearingItem
        case .custom:
            // A PNG of at most 256 x 256 points, checked before it is decoded (``RemoteLayerPNG``), else the arrow.
            guard let png = message.png.flatMap({
                      RemoteLayerPNG(base64: $0, maxBytes: Self.maxCursorBytes, maxWidth: Self.maxCursorPixels, maxHeight: Self.maxCursorPixels)
                  }),
                  let decoded = png.decode(), decoded.points.width <= Self.maxCursorPoints, decoded.points.height <= Self.maxCursorPoints
            else { return .arrow }
            return NSCursor(image: NSImage(cgImage: decoded.image, size: decoded.points), hotSpot: NSPoint(x: message.hotX, y: message.hotY))
        }
    }

    /// A custom cursor's largest side: 256 points (PROTOCOL.md, "Limits"), in pixels at 2x at most, and its PNG's bytes.
    static let maxCursorPoints: CGFloat = 256
    static let maxCursorPixels = 512
    static let maxCursorBytes = 2 * 1024 * 1024
}
