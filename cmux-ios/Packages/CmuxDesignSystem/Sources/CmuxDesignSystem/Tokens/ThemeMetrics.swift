import CoreGraphics

/// Spacing steps on the 4 pt grid.
public struct ThemeSpacing: Sendable, Hashable {
    public var xxs: CGFloat = 2
    public var xs: CGFloat = 4
    public var s: CGFloat = 8
    public var m: CGFloat = 12
    public var l: CGFloat = 16
    public var xl: CGFloat = 20
    public var xxl: CGFloat = 24
    public var xxxl: CGFloat = 32

    public init() {}
}

/// Corner radii. All corners are continuous.
public struct ThemeRadii: Sendable, Hashable {
    public var avatar: CGFloat = 10
    public var codeBox: CGFloat = 12
    public var input: CGFloat = 14
    public var selectedRow: CGFloat = 14
    public var card: CGFloat = 20
    public var composer: CGFloat = 24
    public var group: CGFloat = 26
    public var sidebarCard: CGFloat = 44

    public init() {}
}

/// Sizes of the fixed parts of the interface.
public struct ThemeMetrics: Sendable, Hashable {
    public var spacing = ThemeSpacing()
    public var radii = ThemeRadii()

    public var sideMargin: CGFloat = 20
    public var minimumHitTarget: CGFloat = 44
    public var glassButton: CGFloat = 44
    public var glassSymbol: CGFloat = 17
    public var floatingButton: CGFloat = 56
    public var smallCircle: CGFloat = 36
    public var buttonLargeHeight: CGFloat = 52
    public var buttonWelcomeHeight: CGFloat = 50
    public var buttonWelcomeGap: CGFloat = 8
    public var buttonInlineHeight: CGFloat = 40
    public var buttonInlinePadding: CGFloat = 20
    public var sidebarCapsuleHeight: CGFloat = 48
    public var settingsRowHeight: CGFloat = 52
    public var settingsIconFrame: CGFloat = 22
    public var listRowHeight: CGFloat = 60
    public var teamRowHeight: CGFloat = 60
    public var teamAvatar: CGFloat = 36
    public var accountAvatar: CGFloat = 40
    public var statusDot: CGFloat = 8
    public var macDot: CGFloat = 7
    public var macDotSpacing: CGFloat = 4
    public var macDotLimit = 5
    public var inputHeight: CGFloat = 52
    public var codeBoxSize = CGSize(width: 48, height: 56)
    public var codeBoxGap: CGFloat = 8
    public var composerMinHeight: CGFloat = 96
    public var composerSideMargin: CGFloat = 12
    public var emptyStateSymbol: CGFloat = 28
    public var emptyStateMaxWidth: CGFloat = 300
    public var launchMark: CGFloat = 72
    public var hairline: CGFloat = 0.5

    public init() {}

    /// The team drawer's width: three quarters of the screen, between 300 and 360.
    public func sidebarWidth(forScreenWidth width: CGFloat) -> CGFloat {
        min(360, max(300, (width * 0.75).rounded()))
    }
}
