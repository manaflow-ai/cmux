public import AppKit
import CmuxNextWakeups

/// A wait counted in display frames, for work that follows what the glass shows: a pane's swap is on the glass a
/// frame or more after the turn that made it, and a page's pixels some frames after the page said it drew.
@MainActor
public enum DisplayFrames {
    /// Runs `body` in the tick of the `count`th display frame of `view`'s window from now (the app's own frames while
    /// it has no window; now when `count` is 0), and at once when that window closes first. What it returns stops the
    /// wait: `body` does not run then. Not from inside `body`, whose tick ends the wait by itself.
    @discardableResult
    public static func after(_ count: Int, of view: NSView?, owner: String,
                             _ body: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        guard count > 0 else {
            body()
            return {}
        }
        let frames = Countdown(count)
        let client = FrameClient(owner: owner, isAnimation: false,
                                 scheduler: { [weak view] in view.map(FrameScheduler.forView) ?? .app },
                                 dropped: body) { _ in
            frames.left -= 1
            guard frames.left <= 0 else { return true }
            body()
            return false
        }
        client.activate()
        return { client.deactivate() }
    }

    @MainActor
    private final class Countdown {
        var left: Int
        init(_ count: Int) { left = count }
    }
}
