import AppKit
import CmuxNextWakeups

/// Chrome's Reload/Stop rules (`ReloadButton::ChangeMode`): when a load ends under the pointer, Stop stays (disabled)
/// until the pointer leaves or 1350 ms pass, so a second click meant for Stop does not reload; after a reload click
/// the button does not turn into Stop under the pointer, and ignores clicks, for the double-click interval.
@MainActor
final class ReloadButtonMode {
    enum Mode { case reload, stop }
    enum Press { case reload, stop, ignored }

    /// The mode on screen.
    private(set) var visible = Mode.reload
    /// The page's mode (loading or not).
    private var intended = Mode.reload
    private(set) var isEnabled = true
    var isHovered: () -> Bool = { false }
    var isMenuShowing: () -> Bool = { false }
    /// Shows `visible` and `isEnabled` on the button.
    var apply: () -> Void = {}
    private let doubleClick = DemandTimer(owner: "ReloadButtonMode.doubleClick")
    private let modeSwitch = DemandTimer(owner: "ReloadButtonMode.modeSwitch")
    /// Chrome's hold of Stop under the pointer (`mode_switch_timer_delay_`).
    static let stopHold: Duration = .milliseconds(1350)

    /// The page started (`.stop`) or ended (`.reload`) a load; `force` shows it now.
    func change(to mode: Mode, force: Bool = false) {
        intended = mode
        if force || !isHovered() || (mode == .stop ? !doubleClick.isScheduled : visible != .stop) {
            doubleClick.cancel()
            modeSwitch.cancel()
            show(mode, enabled: true)
        } else if visible != .reload {
            // A load ended under the pointer: Stop stays, disabled, until the pointer leaves or the hold ends.
            show(visible, enabled: false)
            if !modeSwitch.isScheduled {
                modeSwitch.schedule(after: Self.stopHold) { @MainActor [weak self] in
                    guard let self else { return }
                    change(to: intended, force: true)
                }
            }
        }
    }

    func pointerExited() {
        if !isMenuShowing() { change(to: intended, force: true) }
    }

    /// A click: Stop stops and shows Reload at once; Reload reloads unless the last reload's double-click interval
    /// still runs.
    func pressed() -> Press {
        if visible == .stop {
            change(to: .reload, force: true)
            return .stop
        }
        guard !doubleClick.isScheduled else { return .ignored }
        doubleClick.schedule(after: .seconds(NSEvent.doubleClickInterval)) { @MainActor [weak self] in
            guard let self, !isMenuShowing() else { return }
            change(to: intended)
        }
        return .reload
    }

    private func show(_ mode: Mode, enabled: Bool) {
        guard mode != visible || enabled != isEnabled else { return }
        visible = mode
        isEnabled = enabled
        apply()
    }
}
