public import CoreGraphics

// Metric and scale range clamps split from `DesignSettings` to keep it under the god-file budget.
extension DesignSettings {
    public static func allowedRange(_ key: MetricKey) -> ClosedRange<CGFloat> {
        switch key {
        case .sidebarWidth: 160...420
        case .sidebarRowHeight: 20...48
        case .spaceButtonSpacing: 18...48
        case .tabStripHeight: 22...44
        case .tabMaxWidth: 120...320
        case .tabMinActiveWidth: 32...200
        case .tabMinInactiveWidth: 16...120
        case .tabPinnedWidth: 24...120
        case .paletteRowHeight: 26...48
        case .columnGap: 0...24
        case .dividerThickness: 0...6
        case .dividerHitWidth: 1...24
        case .panelCornerRadius: 0...20
        case .chromeFontSize: 10...20
        case .tabFontSize: 10...18
        case .titlebarHeight: 24...56
        case .sidebarRowInset, .sidebarRowPadding: 0...24
        case .sidebarRowGap: 0...12
        case .sidebarRowHeightWithSubtitle: 28...96
        case .toolbarButtonActiveFill: 0...0.4
        case .headerDivider: 0...1
        case .toolbarButtonSize: 16...40
        case .toolbarButtonGap: 0...16
        case .toolbarButtonCornerRadius: 0...20
        case .spacingScale: 0.5...2
        case .composerPadding: 0...24
        case .composerMinHeight: 32...160
        }
    }

    /// Clamps the app-wide interface scale to the supported range.
    public static func clampedUIScale(_ value: CGFloat) -> CGFloat {
        min(max(value, 0.25), 5)
    }

    public static func clampedInterfaceScale(_ value: CGFloat) -> CGFloat {
        min(max(value, 0.9), 1.25)
    }
}
