import CoreGraphics
import Foundation

/// A colour as the renderer draws it: straight (not premultiplied) sRGB components, 0...1. Presenters convert their
/// platform colours once (`init(cgColor:)`), so a row's display list holds no AppKit or UIKit objects and can be
/// laid out off the main thread.
public struct ListColor: Hashable, Sendable {
    public var r: Float, g: Float, b: Float, a: Float

    public init(r: Float, g: Float, b: Float, a: Float = 1) {
        (self.r, self.g, self.b, self.a) = (r, g, b, a)
    }

    /// `0xRRGGBB` with an alpha.
    public init(hex: UInt32, alpha: Float = 1) {
        self.init(r: Float((hex >> 16) & 0xFF) / 255, g: Float((hex >> 8) & 0xFF) / 255, b: Float(hex & 0xFF) / 255,
                  a: alpha)
    }

    /// Any CGColor, converted to sRGB (a dynamic NSColor or UIColor must be resolved for the appearance first:
    /// `NSColor.cgColor` inside `NSAppearance.performAsCurrentDrawingAppearance`, `UIColor.resolvedColor(with:)`).
    public init(cgColor: CGColor) {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let converted = cgColor.converted(to: srgb, intent: .defaultIntent, options: nil) ?? cgColor
        let c = converted.components ?? [0, 0, 0, 1]
        switch c.count {
        case 2: self.init(r: Float(c[0]), g: Float(c[0]), b: Float(c[0]), a: Float(c[1]))
        case 4...: self.init(r: Float(c[0]), g: Float(c[1]), b: Float(c[2]), a: Float(c[3]))
        default: self.init(r: 0, g: 0, b: 0, a: 1)
        }
    }

    public var cgColor: CGColor {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGColor(colorSpace: srgb, components: [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(a)])
            ?? CGColor(gray: 0, alpha: 1)
    }

    public func withAlpha(_ alpha: Float) -> ListColor { ListColor(r: r, g: g, b: b, a: alpha) }

    /// Relative luminance (sRGB weights on the encoded values): over 0.5 is light ink.
    public var luminance: Float { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    public static let clear = ListColor(r: 0, g: 0, b: 0, a: 0)
    public static let black = ListColor(r: 0, g: 0, b: 0)
    public static let white = ListColor(r: 1, g: 1, b: 1)
}

/// Which corners of a rectangle are rounded.
public struct ListCorners: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let topLeft = ListCorners(rawValue: 1)
    public static let topRight = ListCorners(rawValue: 2)
    public static let bottomRight = ListCorners(rawValue: 4)
    public static let bottomLeft = ListCorners(rawValue: 8)
    public static let all: ListCorners = [.topLeft, .topRight, .bottomRight, .bottomLeft]
    public static let top: ListCorners = [.topLeft, .topRight]
    public static let bottom: ListCorners = [.bottomLeft, .bottomRight]
}

/// How a rounded corner bends (`CALayer.cornerCurve`): a quarter circle, or Apple's continuous corner, which starts
/// further along each edge (1.528 times the radius) and eases into the turn with no jump in curvature.
public enum ListCornerCurve: UInt8, Hashable, Sendable {
    case circular
    case continuous
}

/// A border drawn inside a rectangle's edge (as `CALayer.borderWidth` does).
public struct ListStroke: Hashable, Sendable {
    public var width: CGFloat
    public var color: ListColor
    public init(width: CGFloat, color: ListColor) { (self.width, self.color) = (width, color) }
}

/// A stable name for one primitive of a row, so the motion engine can animate it between two layouts of the row
/// (a chevron's rotation, a badge appearing, an unread dot fading out). Built from a string once.
public struct ListTag: Hashable, Sendable, ExpressibleByStringLiteral {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// FNV-1a of the name, never 0 (0 means untagged).
    public init(_ name: String) {
        var hash: UInt32 = 2_166_136_261
        for byte in name.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        rawValue = hash == 0 ? 1 : hash
    }
    public init(stringLiteral value: String) { self.init(value) }
    public static let none = ListTag(rawValue: 0)
    /// The tag of text drawn with a name (`ListDisplayBuilder.text(_:...name:)`).
    public static func text(_ name: String) -> ListTag { ListTag("text:" + name) }
}
