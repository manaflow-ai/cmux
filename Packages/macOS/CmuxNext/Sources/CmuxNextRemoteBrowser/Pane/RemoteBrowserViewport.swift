public import CoreGraphics

#if DEBUG
/// The page size a remote tab asks the host for (`rb.screen`, RT4): the
/// pane's size in CSS pixels at the pane's backing scale. CSS sizes are whole
/// points (the page sees integer `innerWidth`), so the pixel size is exact.
public nonisolated struct RemoteBrowserViewport: Sendable, Hashable {
    /// Default display refresh rate when no screen is attached.
    public static let defaultRefreshHz = 60
    /// Upper bound on negotiated refresh rate (120 Hz ProMotion).
    public static let maxRefreshHz = 120

    public let cssWidth: Int
    public let cssHeight: Int
    public let scale: CGFloat
    /// The pane screen's refresh rate in Hz (1...120; defaults to 60 when unknown).
    public let refreshHz: Int
    /// True when the pane has less than one CSS pixel in either direction
    /// (no layout yet, or collapsed): never a size to send the host.
    public let isEmpty: Bool

    /// Clamps a reported display refresh rate into `1...maxRefreshHz`, falling back to `defaultRefreshHz`.
    public static func normalizedRefreshHz(_ value: Int) -> Int {
        guard value > 0 else { return defaultRefreshHz }
        return min(value, maxRefreshHz)
    }

    /// A zero or fractional pane rounds down to whole CSS pixels, never below
    /// one; an unknown scale is 1 and an unknown refresh rate defaults to 60 Hz.
    public init(bounds: CGSize, backingScale: CGFloat, refreshHz: Int = defaultRefreshHz) {
        isEmpty = !(bounds.width >= 1 && bounds.height >= 1)
        cssWidth = max(1, Int(bounds.width.rounded(.down)))
        cssHeight = max(1, Int(bounds.height.rounded(.down)))
        scale = backingScale > 0 ? backingScale : 1
        self.refreshHz = Self.normalizedRefreshHz(refreshHz)
    }

    public var pixelWidth: Int { Int((CGFloat(cssWidth) * scale).rounded()) }
    public var pixelHeight: Int { Int((CGFloat(cssHeight) * scale).rounded()) }
}
#endif
