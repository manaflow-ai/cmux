import AppKit

/// How the immersive onboarding stage sits on the display.
///
/// `.window` (the default): the stage is one normal, large, titled window the person can resize, move, switch away
/// from and come back to; the Dock and menu bar stay. People found the old display-filling stage hard to leave and
/// felt rushed through it (cmux-next onboarding feedback, 2026-12).
/// `.fullScreen`: the original stage over the whole display, above the Dock and menu bar. Kept for comparison
/// captures only, with `CMUX_ONBOARDING_FULL_SCREEN=1`.
nonisolated enum ImmersiveStageMode: Sendable, Equatable {
    case window
    case fullScreen

    /// This process's mode, read once.
    static let current = ImmersiveStageMode(environment: ProcessInfo.processInfo.environment)

    init(environment: [String: String]) {
        self = environment["CMUX_ONBOARDING_FULL_SCREEN"] == "1" ? .fullScreen : .window
    }

    var isWindowed: Bool { self == .window }
}

/// Geometry of the windowed stage: the window's frame on the display and the stage rect inside it.
/// The stage rect is the window less its transparent title bar strip, so the traffic lights and the drag area
/// stay uncovered and every stage surface lays out from it as it did from the display's frame.
nonisolated enum ImmersiveStageWindowGeometry {
    /// Height of the window's transparent title bar strip above the stage.
    static let titlebarHeight: CGFloat = 28
    /// The smallest stage the Tour's showcase window and its bands fit in (`SplashStageGeometry.stageMetrics`
    /// keeps the showcase at least 920 by 440 points).
    static let minimumStageSize = NSSize(width: 1100, height: 720)

    /// The window's opening frame: about nine tenths of `visible` (the display less Dock and menu bar), centered,
    /// never smaller than the minimum stage unless the display itself is.
    static func initialWindowFrame(visible: NSRect) -> NSRect {
        let minimum = minimumWindowSize
        let width = min(visible.width, max(minimum.width, round(visible.width * 0.9)))
        let height = min(visible.height, max(minimum.height, round(visible.height * 0.9)))
        return NSRect(
            x: round(visible.minX + (visible.width - width) * 0.5),
            y: round(visible.minY + (visible.height - height) * 0.5),
            width: width,
            height: height
        )
    }

    /// The window's minimum frame size: the minimum stage plus the title bar strip and edge margins.
    static var minimumWindowSize: NSSize {
        NSSize(width: minimumStageSize.width + edgeInset * 2, height: minimumStageSize.height + titlebarHeight + edgeInset)
    }

    /// Margin left uncovered on the window's left, right and bottom edges, so the stage surfaces (separate windows
    /// above it) never sit on the edges the person drags to resize.
    static let edgeInset: CGFloat = 4

    /// The stage rect inside a window frame: the frame less the title bar strip at its top and the edge margin.
    static func stageFrame(windowFrame: NSRect) -> NSRect {
        let local = stageRectInWindow(size: windowFrame.size)
        return local.offsetBy(dx: windowFrame.minX, dy: windowFrame.minY)
    }

    /// The stage rect in the window's own coordinates (bottom-left origin).
    static func stageRectInWindow(size: NSSize) -> NSRect {
        NSRect(
            x: edgeInset,
            y: edgeInset,
            width: max(0, size.width - edgeInset * 2),
            height: max(0, size.height - titlebarHeight - edgeInset)
        )
    }
}
