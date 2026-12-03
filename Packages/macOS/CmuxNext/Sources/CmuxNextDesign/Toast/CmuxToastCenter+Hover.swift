public import AppKit

// The pointer's hold on a toast and the toast's time (``CmuxToastCenter/setHovered(_:_:)``).
extension CmuxToastCenter {
    // MARK: Hover

    /// The pointer on a toast holds it; leaving starts its full time again.
    ///
    /// The hold never trusts the host's report alone: a pointer exit can go unreported (an exit during a drag from
    /// another view, which tracking areas do not deliver: the terminal's "Option or Shift + drag selects text" hint
    /// shows mid-drag, under the dragging pointer, and stayed until closed, manaflow-ai/cmux#73296). So the toast's
    /// time keeps running while held, and when it ends the host computes the pointer again
    /// (``CmuxToastHosting/refreshPointer(in:)``): a toast still under the pointer gets its full time again, one
    /// the pointer left ends.
    public func setHovered(_ hovered: Bool, _ handle: CmuxToastHandle) {
        guard let entry = entries[handle.serial], entry.hovered != hovered else { return }
        entries[handle.serial]?.hovered = hovered
        if !hovered { startTimer(handle.serial) }
    }

    /// Whether the pointer holds the toast `serial` (tests, diagnostics).
    public func isHeld(serial: Int) -> Bool { entries[serial]?.hovered ?? false }

    // MARK: Time

    func startTimer(_ serial: Int) {
        guard let entry = entries[serial], entry.handle.toast.duration != CmuxToast.untilClosed else { return }
        entry.timer.schedule(after: tuning.shownDuration(of: entry.handle.toast)) { @MainActor [weak self] in
            self?.timeUp(serial)
        }
    }

    /// The toast's time ended: it ends, unless the pointer is on it now (computed again, not the last report).
    private func timeUp(_ serial: Int) {
        guard let entry = entries[serial] else { return }
        if entry.hovered, let window = entry.window {
            host.refreshPointer(in: window)
            if entries[serial]?.hovered == true {
                startTimer(serial)
                return
            }
        }
        end(serial, .timeout)
    }
}
