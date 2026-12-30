public import CmuxNextDesignTokens

nonisolated extension CmuxToastStyle {
    /// What the style draws.
    public var look: CmuxToastLook {
        var look = CmuxToastLook()
        switch self {
        case .standard: break
        case .capsule:
            look.shape = .capsule
            look.glass = .liquid
            look.entrance = .pop
        case .compact: look.compact = true
        case .iconCard:
            look.showsIcon = true
            look.showsDetailLine = true
        case .filledAction: look.fillsAction = true
        case .hoverClose: look.closeOnHover = true
        case .progressRing: look.showsCountdown = true
        case .trailing:
            look.placement = .bottomTrailing
            look.entrance = .slide
        case .accentTinted: look.accentBar = true
        case .solid:
            look.solid = true
            look.entrance = .pop
        case .flat:
            look.solid = true
            look.flat = true
        case .v2:
            look.marksTone = true
            look.inkAction = true
        case .overlayGlass: look.glass = CmuxToastGlass.matching(OverlayGlassVariant.picked)
        }
        return look
    }
}
