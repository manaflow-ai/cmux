// The sidebar measures it (CmuxNextSidebar) and onboarding draws Splash with it (CmuxNextOnboarding):
// it lives here, below both, so the value goes from one to the other as it is, with no JSON between.

/// Exact `1.00x` window-local CSS geometry of the real macOS sidebar + titlebar toolbar band
/// captured from the live `NSWindow` so Splash's intro sidebar aligns at 0.0 px across densities.
public nonisolated struct SplashSidebarMetrics: Codable, Equatable, Sendable {
    public var dividerX: Double
    public var sidebarWidth: Double
    public var toggleCenterX: Double
    public var toggleCenterY: Double
    public var toggleSvgSize: Double
    public var backCenterX: Double
    public var backCenterY: Double
    public var forwardCenterX: Double
    public var forwardCenterY: Double
    public var arrowSvgSize: Double
    public var plusCenterX: Double
    public var plusCenterY: Double
    public var plusSvgSize: Double
    public var searchCenterX: Double
    public var searchCenterBottomY: Double
    public var searchSvgSize: Double
    public var avatarCenterX: Double
    public var avatarCenterBottomY: Double
    public var avatarDiameter: Double
    public var avatarInitial: String
    public var chiefRowTopY: Double
    public var chiefRowHeight: Double
    public var homeIconCenterX: Double
    public var homeIconCenterY: Double
    public var homeIconSvgSize: Double
    public var chiefTextX: Double
    public var webappRowTopY: Double
    public var rowHeight: Double
    public var rowGap: Double
    public var rowFillLeftX: Double
    public var rowFillWidth: Double
    public var rowCornerRadius: Double
    public var workspaceTextX: Double
    public var titleFontSize: Double
    public var titleFontFamily: String?

    public init(
        dividerX: Double,
        sidebarWidth: Double,
        toggleCenterX: Double,
        toggleCenterY: Double,
        toggleSvgSize: Double,
        backCenterX: Double,
        backCenterY: Double,
        forwardCenterX: Double,
        forwardCenterY: Double,
        arrowSvgSize: Double,
        plusCenterX: Double,
        plusCenterY: Double,
        plusSvgSize: Double,
        searchCenterX: Double,
        searchCenterBottomY: Double,
        searchSvgSize: Double,
        avatarCenterX: Double,
        avatarCenterBottomY: Double,
        avatarDiameter: Double,
        avatarInitial: String,
        chiefRowTopY: Double,
        chiefRowHeight: Double,
        homeIconCenterX: Double,
        homeIconCenterY: Double,
        homeIconSvgSize: Double,
        chiefTextX: Double,
        webappRowTopY: Double,
        rowHeight: Double,
        rowGap: Double,
        rowFillLeftX: Double,
        rowFillWidth: Double,
        rowCornerRadius: Double,
        workspaceTextX: Double,
        titleFontSize: Double,
        titleFontFamily: String?
    ) {
        self.dividerX = dividerX
        self.sidebarWidth = sidebarWidth
        self.toggleCenterX = toggleCenterX
        self.toggleCenterY = toggleCenterY
        self.toggleSvgSize = toggleSvgSize
        self.backCenterX = backCenterX
        self.backCenterY = backCenterY
        self.forwardCenterX = forwardCenterX
        self.forwardCenterY = forwardCenterY
        self.arrowSvgSize = arrowSvgSize
        self.plusCenterX = plusCenterX
        self.plusCenterY = plusCenterY
        self.plusSvgSize = plusSvgSize
        self.searchCenterX = searchCenterX
        self.searchCenterBottomY = searchCenterBottomY
        self.searchSvgSize = searchSvgSize
        self.avatarCenterX = avatarCenterX
        self.avatarCenterBottomY = avatarCenterBottomY
        self.avatarDiameter = avatarDiameter
        self.avatarInitial = avatarInitial
        self.chiefRowTopY = chiefRowTopY
        self.chiefRowHeight = chiefRowHeight
        self.homeIconCenterX = homeIconCenterX
        self.homeIconCenterY = homeIconCenterY
        self.homeIconSvgSize = homeIconSvgSize
        self.chiefTextX = chiefTextX
        self.webappRowTopY = webappRowTopY
        self.rowHeight = rowHeight
        self.rowGap = rowGap
        self.rowFillLeftX = rowFillLeftX
        self.rowFillWidth = rowFillWidth
        self.rowCornerRadius = rowCornerRadius
        self.workspaceTextX = workspaceTextX
        self.titleFontSize = titleFontSize
        self.titleFontFamily = titleFontFamily
    }
}
