#if canImport(CoreGraphics)
public import CoreGraphics

/// A full-color tab image (favicon). Compared by identity so that updating
/// a tab with the same image object does not redraw it.
public final class TabImage: Hashable, @unchecked Sendable {
    // CGImage is immutable once created, which makes the unchecked Sendable sound.
    public let cgImage: CGImage

    public init(_ cgImage: CGImage) {
        self.cgImage = cgImage
    }

    public static func == (lhs: TabImage, rhs: TabImage) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
#endif
