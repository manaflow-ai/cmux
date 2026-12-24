import AppKit

extension OnboardingCalculatorDemoController {
    static func targetFrame(anchoredTo appRect: NSRect) -> NSRect {
        let winSize = Self.windowSize
        // Place the Calculator gracefully over the right-side workspace area of the showcase window
        // so the user watches Agent Chat on the left and native macOS Calculator on the right side by side.
        let cardTargetX = round(appRect.minX + appRect.width * 0.69 - Self.cardWidth * 0.5)
        let cardTargetY = round(appRect.midY - Self.cardHeight * 0.5 + 4)
        return NSRect(
            x: cardTargetX - Self.padX,
            y: cardTargetY - Self.padY,
            width: winSize.width,
            height: winSize.height
        )
    }

    func reposition(anchoredTo appRect: NSRect, level: NSWindow.Level) {
        guard let win = window, win.isVisible else { return }
        win.setLockedFrame(Self.targetFrame(anchoredTo: appRect), display: true)
        if win.level != level {
            win.level = level
        }
    }

    func orderIntoTheater(_ win: ImmersiveStageWindow, parent: ImmersiveStageWindow?) {
        if let parent, parent.isVisible {
            parent.addChildWindow(win, ordered: .above)
        } else {
            win.orderFront(nil)
        }
    }

    func removeFromTheater(_ win: ImmersiveStageWindow) {
        win.parent?.removeChildWindow(win)
        win.orderOut(nil)
    }
}
