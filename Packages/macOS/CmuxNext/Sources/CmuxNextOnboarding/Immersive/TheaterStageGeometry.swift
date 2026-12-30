import AppKit
import CmuxNextDesign
import QuartzCore

/// Shared geometry for the launch curtain, tour windows and web overlay.
/// Center in display-local coordinates, then translate to the desktop so a
/// display left of the main display rounds the same way as the web overlay.
enum SplashStageGeometry {
    static let theaterCornerRadius: CGFloat = 20

    struct StageMetrics {
        let stageFrame: NSRect
        let safeTop: CGFloat
        let safeBottom: CGFloat
        let topBandRect: NSRect
        let showcaseAppRect: NSRect
        let bottomBandRect: NSRect
        let splashWindowAppKitRect: NSRect
        let splashWindowCSSRect: CGRect
        let terminalRectAppKit: NSRect
        let opticalScale: CGFloat
    }

    static func notchTop(for screen: NSScreen?) -> CGFloat {
        max(0, screen?.safeAreaInsets.top ?? 0)
    }

    /// Default centered Theater Window frame strictly inside `visibleFrame`.
    static func theaterWindowFrame(in visibleFrame: NSRect) -> NSRect {
        let maxW = max(1, visibleFrame.width)
        let maxH = max(1, visibleFrame.height)
        let fitW = maxW > 48 ? maxW - 24 : maxW
        let fitH = maxH > 48 ? maxH - 24 : maxH
        // A width cap alone still stretches the tour on short ultrawide displays.
        let height = min(fitH, 1040, max(700, round(maxH * 0.88)))
        let width = min(fitW, 1680, max(1080, round(maxW * 0.88)), floor(height * 16 / 9))
        let x = visibleFrame.minX + round((maxW - width) * 0.5)
        let y = visibleFrame.minY + round((maxH - height) * 0.5)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    /// Keeps a dragged Theater Window below the Menu Bar and reachable on screen.
    static func clampedTheaterOrigin(_ origin: NSPoint, size: NSSize, visibleFrame: NSRect) -> NSPoint {
        let minVisibleX = min(160, size.width * 0.5)
        let minVisibleY = min(120, size.height * 0.5)
        let minX = visibleFrame.minX - size.width + minVisibleX
        let maxX = visibleFrame.maxX - minVisibleX
        let minY = visibleFrame.minY - size.height + minVisibleY
        let maxY = visibleFrame.maxY - size.height
        let clampedX = minX <= maxX ? max(minX, min(maxX, origin.x)) : visibleFrame.minX
        let clampedY = minY <= maxY ? max(minY, min(maxY, origin.y)) : visibleFrame.maxY - size.height
        return NSPoint(x: round(clampedX), y: round(clampedY))
    }

    static func stageMetrics(visibleFrame: NSRect, originOverride: NSPoint? = nil) -> StageMetrics {
        var frame = theaterWindowFrame(in: visibleFrame)
        if let originOverride {
            frame.origin = clampedTheaterOrigin(originOverride, size: frame.size, visibleFrame: visibleFrame)
        }
        return stageMetrics(stageFrame: frame)
    }

    static func stageMetrics(stageFrame: NSRect) -> StageMetrics {
        let topMargin: CGFloat = 10
        let bottomMargin: CGFloat = 10
        let usable = NSRect(
            x: stageFrame.minX,
            y: stageFrame.minY + bottomMargin,
            width: stageFrame.width,
            height: max(1, stageFrame.height - topMargin - bottomMargin)
        )
        let topHeight: CGFloat = round(min(132, max(100, usable.height * 0.14)))
        let bottomHeight: CGFloat = round(min(114, max(88, usable.height * 0.125)))
        let verticalGap: CGFloat = 10
        let rawAppH = max(1, usable.height - topHeight - bottomHeight - verticalGap * 2)
        let sideMargin = max(28, min(68, round(usable.width * 0.045)))
        let maxScreenW = max(1, usable.width - sideMargin * 2)
        let appMaxWidth = min(1600, maxScreenW, floor(rawAppH * 2.02))
        let appMaxHeight = min(rawAppH, round(appMaxWidth / 1.48))
        let middleMinY = usable.minY + bottomHeight + verticalGap
        let appY = middleMinY + round((rawAppH - appMaxHeight) * 0.5)
        let appRect = NSRect(
            x: usable.minX + round((usable.width - appMaxWidth) * 0.5),
            y: appY,
            width: appMaxWidth,
            height: appMaxHeight
        )
        let topRect = NSRect(
            x: usable.minX,
            y: usable.maxY - topHeight,
            width: usable.width,
            height: topHeight
        )
        let bottomRect = NSRect(
            x: usable.minX,
            y: usable.minY,
            width: usable.width,
            height: bottomHeight
        )

        let aspect = appRect.width / max(1, appRect.height)
        let safeTop: CGFloat = 10
        let safeBottom: CGFloat = 14
        let sUsableH = stageFrame.height - safeTop - safeBottom
        let headerReserve = min(172, max(146, round(stageFrame.height * 0.185)))
        let footerReserve = min(108, max(88, round(stageFrame.height * 0.115)))
        let maxW = min(appRect.width, 1320, max(680, appRect.width * 0.78))
        let maxH = min(max(1, sUsableH - headerReserve - footerReserve), 720, max(340, appRect.height * 0.80))
        let sw = round(min(maxW, maxH * aspect))
        let sh = round(sw / aspect)
        let minTopCSS = safeTop + headerReserve
        let maxTopCSS = max(minTopCSS, stageFrame.height - safeBottom - sh - footerReserve)
        let idealTopCSS = round(minTopCSS + (maxTopCSS - minTopCSS) * 0.50)
        let winTopCSS = round(max(minTopCSS, min(maxTopCSS, idealTopCSS)))
        let winLeftCSS = round((stageFrame.width - sw) * 0.5)
        let splashAppKit = NSRect(
            x: stageFrame.minX + winLeftCSS,
            y: stageFrame.maxY - winTopCSS - sh,
            width: sw,
            height: sh
        )
        let splashCSS = CGRect(x: winLeftCSS, y: winTopCSS, width: sw, height: sh)

        let introW = round(min(sw, 780, max(500, sw * 0.64)))
        let introH = round(min(sh, 478, max(326, min(sh * 0.74, introW * 0.613))))
        let introLeftCSS = round((stageFrame.width - introW) * 0.5)
        let introTopCSS = round(winTopCSS + (sh - introH) * 0.5)
        let termRect = NSRect(
            x: introLeftCSS,
            y: stageFrame.height - introTopCSS - introH,
            width: introW,
            height: introH
        )

        return StageMetrics(
            stageFrame: stageFrame,
            safeTop: safeTop,
            safeBottom: safeBottom,
            topBandRect: topRect,
            showcaseAppRect: appRect,
            bottomBandRect: bottomRect,
            splashWindowAppKitRect: splashAppKit,
            splashWindowCSSRect: splashCSS,
            terminalRectAppKit: termRect,
            opticalScale: sw / max(1, appRect.width)
        )
    }

    static func personalizeAppRect(in stageFrame: NSRect) -> NSRect {
        let sideMargin = max(24, min(64, round(stageFrame.width * 0.045)))
        let topMargin = max(46, round(stageFrame.height * 0.065))
        let bottomMargin = max(44, round(stageFrame.height * 0.065))
        let availH = max(1, stageFrame.height - topMargin - bottomMargin)
        let availW = max(1, stageFrame.width - sideMargin * 2)
        let width = min(1560, availW, floor(availH * 1.92))
        let height = min(availH, round(width / 1.48))
        return NSRect(
            x: stageFrame.minX + round((stageFrame.width - width) * 0.5),
            y: stageFrame.minY + bottomMargin + round((availH - height) * 0.5),
            width: width,
            height: height
        )
    }

    static func terminalMetrics(stageFrame: NSRect) -> (rect: NSRect, opticalScale: CGFloat) {
        let m = stageMetrics(stageFrame: stageFrame)
        return (m.terminalRectAppKit, m.opticalScale)
    }

    /// Applies the rounded obsidian Theater Window silhouette and glass rim to a layer-backed container.
    @MainActor
    private static let theaterBorderColor = NSColor.white.withAlphaComponent(0.16).cgColor // colour-allow: approved immersive onboarding studio palette
    private static let theaterCatchlightColor = NSColor.white.withAlphaComponent(0.12).cgColor // colour-allow: approved immersive onboarding studio palette
    private static let theaterCatchlightActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
    static func applyTheaterSurfaceChrome(to view: NSView, topCatchlight: CALayer) {
        view.wantsLayer = true; guard let root = view.layer else { return }
        let scale = max(1, view.window?.backingScaleFactor ?? WindowlessScale.current ?? 2), border = 1.0 / scale
        if root.cornerRadius != theaterCornerRadius { root.cornerRadius = theaterCornerRadius }
        if root.cornerCurve != .continuous { root.cornerCurve = .continuous }; if !root.masksToBounds { root.masksToBounds = true }
        if root.borderWidth != border { root.borderWidth = border }; if root.borderColor != theaterBorderColor { root.borderColor = theaterBorderColor }
        if topCatchlight.backgroundColor != theaterCatchlightColor { topCatchlight.backgroundColor = theaterCatchlightColor }
        if topCatchlight.superlayer !== root { topCatchlight.actions = theaterCatchlightActions; root.addSublayer(topCatchlight) }
        let catchlightFrame = CGRect(x: 0, y: max(0, view.bounds.height - border), width: view.bounds.width, height: border)
        if topCatchlight.frame != catchlightFrame { topCatchlight.frame = catchlightFrame }
    }
}
