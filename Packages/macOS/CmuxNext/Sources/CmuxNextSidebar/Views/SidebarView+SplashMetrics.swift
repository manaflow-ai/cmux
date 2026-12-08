public import AppKit
import CmuxNextDesign
import CmuxNextIcons
public import Foundation

/// Live `1.00x` AppKit-measured geometry of the real sidebar + titlebar toolbar band in
/// window-local CSS coordinates (top-left origin, points) so Splash onboarding crossfades onto
/// the real sidebar with 0.0 px drift across every density, text size, custom font, and width.
private nonisolated struct SidebarSplashPayload: Encodable, Sendable {
    var dividerX: Double
    var sidebarWidth: Double
    var toggleCenterX: Double
    var toggleCenterY: Double
    var toggleSvgSize: Double
    var backCenterX: Double
    var backCenterY: Double
    var forwardCenterX: Double
    var forwardCenterY: Double
    var arrowSvgSize: Double
    var plusCenterX: Double
    var plusCenterY: Double
    var plusSvgSize: Double
    var searchCenterX: Double
    var searchCenterBottomY: Double
    var searchSvgSize: Double
    var avatarCenterX: Double
    var avatarCenterBottomY: Double
    var avatarDiameter: Double
    var avatarInitial: String
    var chiefRowTopY: Double
    var chiefRowHeight: Double
    var homeIconCenterX: Double
    var homeIconCenterY: Double
    var homeIconSvgSize: Double
    var chiefTextX: Double
    var webappRowTopY: Double
    var rowHeight: Double
    var rowGap: Double
    var rowFillLeftX: Double
    var rowFillWidth: Double
    var rowCornerRadius: Double
    var workspaceTextX: Double
    var titleFontSize: Double
    var titleFontFamily: String?
}

extension SidebarView {
    /// Captures exact laid-out frames of the sidebar's titlebar controls, Chief/Home row, first
    /// workspace row, footer avatar, and footer search button as JSON for `SplashSidebarMetrics`.
    public func splashGeometryJSON(
        dividerX contentMinX: CGFloat,
        toggleFrame: CGRect?,
        backFrame: CGRect?,
        forwardFrame: CGRect?
    ) -> Data? {
        guard let window, bounds.width > 40 else { return nil }
        layoutSubtreeIfNeeded()
        let winH = window.frame.height
        guard winH > 100 else { return nil }

        let width = bounds.width
        let dividerX = contentMinX > 40 ? contentMinX : (width + (CornerFlush.current.sidebarGap ?? Metrics.mainPaneGutter))
        let plusRect = newButton.convert(newButton.bounds, to: nil)
        let plusCenterY = winH - plusRect.midY
        let plusSvgSize = Metrics.addGlyphExtent * 24.0 / 14.0

        let searchRect = searchButton.convert(searchButton.bounds, to: nil)
        let searchSvgSize = CGFloat.iconRowSize(forLabelPointSize: Metrics.iconSize)

        let avatarDiameterDefault = SidebarStyle.avatarDiameter
        var avatarCenterX = SidebarStyle.horizontalInset + SidebarStyle.contentInset + avatarDiameterDefault / 2
        var avatarCenterBottomY = searchRect.height > 1 ? searchRect.midY : (SidebarStyle.bottomInset + avatarDiameterDefault / 2)
        var avatarDiameter = avatarDiameterDefault
        var avatarInitial = ""
        if let profileView = footerBand.profileControl?.view {
            let circle = profileView.avatarView.convert(profileView.avatarView.circleFrame, to: nil)
            if circle.width > 4 {
                avatarCenterX = circle.midX
                avatarCenterBottomY = circle.midY
                avatarDiameter = circle.width
            }
            avatarInitial = profileView.avatarView.avatar?.initial ?? ""
        }

        let rowHeight = SidebarDensityTokens.rowHeight
        let rowGap = SidebarDensityTokens.rowSpacing
        let outerInset = SidebarStyle.horizontalInset
        let contentInset = SidebarStyle.contentInset
        let rowCornerRadius = SidebarStyle.rowCornerRadius
        let defaultRowFillWidth = max(40, width - outerInset * 2)

        // Chief / Home row lives in `aboveRegion` or inside a list block (`list.blockRegions`).
        let topRows: [(row: SidebarItemRowView, cssTop: CGFloat, rect: CGRect)] = ([aboveRegion] + list.blockRegions)
            .flatMap { $0.itemViews.values }
            .compactMap { v in
                guard !v.isHidden, v.bounds.height > 4, !v.showsAvatar else { return nil }
                let r = v.convert(v.bounds, to: nil)
                return (v, winH - r.maxY, r)
            }
            .sorted { $0.cssTop < $1.cssTop }

        let chiefCandidate = topRows.first {
            $0.row.info.icon == .home || $0.row.titleText.caseInsensitiveCompare("Chief") == .orderedSame
        } ?? topRows.first

        var chiefRowTopY = titlebarHeight + SidebarDensityTokens.topPadding
        var chiefRowHeight = rowHeight
        var homeIconSvgSize = SidebarStyle.rowGlyphOpticalSide
        var homeIconCenterX = outerInset + contentInset + SidebarStyle.iconBox / 2
        var homeIconCenterY = chiefRowTopY + chiefRowHeight / 2
        var chiefTextX = outerInset + contentInset + SidebarStyle.iconBox + Metrics.space2
        if let firstTop = chiefCandidate {
            chiefRowTopY = firstTop.cssTop
            chiefRowHeight = firstTop.rect.height
            if let ink = firstTop.row.glyphInkFrame {
                let inkWin = firstTop.row.convert(ink, to: nil)
                if inkWin.width > 4 {
                    homeIconCenterX = inkWin.midX
                    homeIconCenterY = winH - inkWin.midY
                    homeIconSvgSize = inkWin.width
                }
            } else {
                let iconRect = firstTop.row.icon.convert(firstTop.row.icon.bounds, to: nil)
                if iconRect.width > 4 {
                    homeIconCenterX = iconRect.midX
                    homeIconCenterY = winH - iconRect.midY
                    homeIconSvgSize = iconRect.width * (19.8 / 24.0)
                }
            }
            let titleFrame = firstTop.row.titleFrame
            if titleFrame.width > 1 {
                let titleWin = firstTop.row.convert(titleFrame, to: nil)
                chiefTextX = titleWin.minX
                chiefRowTopY = winH - titleWin.maxY
                chiefRowHeight = titleWin.height
            }
        }

        // First workspace row (`webapp`) in `list`
        let wsRows: [(row: WorkspaceRowView, cssTop: CGFloat, rect: CGRect)] = list.rowViews.values.compactMap { v in
            guard let ws = v as? WorkspaceRowView, !ws.isHidden, ws.bounds.height > 4 else { return nil }
            let r = ws.convert(ws.bounds, to: nil)
            return (ws, winH - r.maxY, r)
        }.sorted { $0.cssTop < $1.cssTop }

        var webappRowTopY = chiefRowTopY + chiefRowHeight + rowGap
        var rowFillLeftX = outerInset
        var rowFillWidth = defaultRowFillWidth
        var workspaceTextX = outerInset + contentInset
        if let firstWs = wsRows.first {
            webappRowTopY = firstWs.cssTop
            rowFillLeftX = firstWs.rect.minX
            rowFillWidth = firstWs.rect.width
            let titleRect = firstWs.row.title.convert(firstWs.row.title.bounds, to: nil)
            if titleRect.width > 1 {
                workspaceTextX = titleRect.minX
            }
        }

        let font = SidebarStyle.titleFont
        let familyName = font.familyName.flatMap { $0.hasPrefix(".") ? nil : $0 }

        let payload = SidebarSplashPayload(
            dividerX: Double(dividerX),
            sidebarWidth: Double(width),
            toggleCenterX: Double(toggleFrame?.midX ?? 100),
            toggleCenterY: Double(toggleFrame.map { winH - $0.midY } ?? plusCenterY),
            toggleSvgSize: Double(TopRowSpacing.toggleGlyphPointSize * 24.0 / 14.5),
            backCenterX: Double(backFrame?.midX ?? 130),
            backCenterY: Double(backFrame.map { winH - $0.midY } ?? plusCenterY),
            forwardCenterX: Double(forwardFrame?.midX ?? 160),
            forwardCenterY: Double(forwardFrame.map { winH - $0.midY } ?? plusCenterY),
            arrowSvgSize: Double(TopRowSpacing.arrowIconSize),
            plusCenterX: Double(plusRect.midX),
            plusCenterY: Double(plusCenterY),
            plusSvgSize: Double(plusSvgSize),
            searchCenterX: Double(searchRect.midX),
            searchCenterBottomY: Double(searchRect.midY),
            searchSvgSize: Double(searchSvgSize),
            avatarCenterX: Double(avatarCenterX),
            avatarCenterBottomY: Double(avatarCenterBottomY),
            avatarDiameter: Double(avatarDiameter),
            avatarInitial: avatarInitial,
            chiefRowTopY: Double(chiefRowTopY),
            chiefRowHeight: Double(chiefRowHeight),
            homeIconCenterX: Double(homeIconCenterX),
            homeIconCenterY: Double(homeIconCenterY),
            homeIconSvgSize: Double(homeIconSvgSize),
            chiefTextX: Double(chiefTextX),
            webappRowTopY: Double(webappRowTopY),
            rowHeight: Double(rowHeight),
            rowGap: Double(rowGap),
            rowFillLeftX: Double(rowFillLeftX),
            rowFillWidth: Double(rowFillWidth),
            rowCornerRadius: Double(rowCornerRadius),
            workspaceTextX: Double(workspaceTextX),
            titleFontSize: Double(font.pointSize),
            titleFontFamily: familyName
        )
        return Self.encoded(payload)
    }

    /// `payload` as JSON. Nonisolated: no main-actor state, so the encode is not main-actor work.
    private nonisolated static func encoded(_ payload: SidebarSplashPayload) -> Data? {
        try? JSONEncoder().encode(payload)
    }
}
