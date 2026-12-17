import AppKit
import CmuxNextDesign

/// The windowed stage (`ImmersiveStageMode.window`): one titled window the person moves and resizes, every stage
/// surface laid out from its rect; plus the stage's levels and the pure frames the walk's layouts use.
extension ImmersiveOnboardingController {
    enum StageLayer {
        // Full screen: above macOS Dock (level 20) and Menu Bar (level 24) so the backdrop fills the screen
        // edge-to-edge. Windowed: just above `.normal`, so the stack keeps its order while cmux is active and never
        // covers the Dock, the menu bar or a panel. Either way `ImmersiveStageHandoff` drops every window to
        // `.normal` whenever cmux resigns active or another app, panel or alert takes over.
        private static var base: Int { ImmersiveStageMode.current.isWindowed ? NSWindow.Level.normal.rawValue : NSWindow.Level.statusBar.rawValue }
        static var backdrop: NSWindow.Level { NSWindow.Level(rawValue: base + 1) }
        static var app: NSWindow.Level { NSWindow.Level(rawValue: base + 2) }
        static var shield: NSWindow.Level { NSWindow.Level(rawValue: base + 3) }
        static var tourHUD: NSWindow.Level { NSWindow.Level(rawValue: base + 4) }
        static var overlay: NSWindow.Level { NSWindow.Level(rawValue: base + 5) }
    }

    /// The stage's rect and top inset: the windowed stage window's rect under its title bar strip, or the display.
    func stageGeometry() -> (frame: NSRect, notchTop: CGFloat) {
        if ImmersiveStageMode.current.isWindowed, let backdrop = backdropWindow {
            return (ImmersiveStageWindowGeometry.stageFrame(windowFrame: backdrop.frame), 0)
        }
        let screen = resolveLockedStageScreen()
        let frame = screen?.frame ?? backdropWindow?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return (frame, SplashStageGeometry.notchTop(for: screen))
    }

    /// The windowed stage's own window: titled, transparent title bar, resizable and movable. It never takes key
    /// (the overlay page or the featured cmux window does), and its close button skips onboarding as Skip does.
    func makeStageHostWindow(frame: NSRect) -> ImmersiveStageWindow {
        let window = ImmersiveStageWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false,
            acceptsKey: false,
            locksGeometry: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "cmux"
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.minSize = ImmersiveStageWindowGeometry.minimumWindowSize
        window.level = StageLayer.backdrop
        window.appearance = NSAppearance(named: .darkAqua)
        window.onResignKey = { [weak self, weak window] in
            guard let window else { return }
            self?.handleWindowDidResignKey(window)
        }
        window.onStageGeometryChange = { [weak self] in
            self?.handleStageWindowGeometryChange()
        }
        window.onCloseRequest = { [weak self] in
            guard let self, self.isPresented else { return }
            self.state.finish(completed: false)
        }
        return window
    }

    /// The person moved or resized the windowed stage: every stage surface and the featured cmux window follow,
    /// and the stage's display becomes the window's.
    func handleStageWindowGeometryChange() {
        guard isPresented, let backdrop = backdropWindow, !isAnimatingSplashExpansion else { return }
        if let screen = backdrop.screen {
            lockedStageScreen = screen
            lockedStageScreenFrame = screen.frame
            lockedStageScreenScale = screen.backingScaleFactor
        }
        isFollowingStageWindow = true
        defer { isFollowingStageWindow = false }
        applyWindowLayout(stage: state.stage, beat: state.tourBeat)
    }

    /// The app window's frame when the walk ends. A finished walk opens a new person's window as a fresh launch
    /// does (`WindowPlacement.newWindowSize`, centered, inside the visible frame; Leo, 2026-12-07, of the
    /// walk's old full-desktop or tall window: "why is it a square anyways"). With `keepsSaved` (the person
    /// had their own window) and every exit cut short, it is the frame from before the walk, kept on the
    /// visible desktop.
    nonisolated static func restoredAppFrame(saved: NSRect?, visible: NSRect, completed: Bool, keepsSaved: Bool) -> NSRect {
        if completed, !keepsSaved || saved == nil {
            // A new person's first window: the same window a fresh launch without the walk opens.
            return WindowPlacement.frame(size: WindowPlacement.newWindowSize, parentFrame: nil, visible: visible)
        }

        if let saved {
            let width = min(saved.width, visible.width)
            let height = min(saved.height, visible.height)
            let x = max(visible.minX, min(visible.maxX - width, saved.minX))
            let y = max(visible.minY, min(visible.maxY - height, saved.minY))
            return NSRect(x: round(x), y: round(y), width: round(width), height: round(height))
        }
        return visible
    }

    func personalizeAppFrame(screenFrame: NSRect, notchTop: CGFloat) -> NSRect {
        let sideMargin = max(24, min(140, round(screenFrame.width * 0.06)))
        let topMargin = max(max(48, notchTop + 18), round(screenFrame.height * 0.065))
        let bottomMargin = max(72, round(screenFrame.height * 0.085))
        let availH = max(520, screenFrame.height - topMargin - bottomMargin)
        let availW = max(920, screenFrame.width - sideMargin * 2)
        let width = round(min(2480, min(availW, max(min(availW, 1320), availH * 1.92))))
        let height = round(min(availH, max(520, width / 1.48)))
        return NSRect(
            x: round(screenFrame.minX + (screenFrame.width - width) * 0.5),
            y: round(screenFrame.minY + bottomMargin + (availH - height) * 0.5),
            width: width,
            height: height
        )
    }
}
