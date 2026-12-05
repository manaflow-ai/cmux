public import AppKit
import CmuxNextActions
import Darwin

/// The compact load beside the menu bar icon (`app.menuBarLoad`, off by default): this Mac's
/// processor and memory use ("42% CPU · 71% Mem", worded in Rust: ``MenuBarMenuSpec/loadTitle(_:)``).
/// While it follows a button it reads three sysctl-level numbers every ``interval`` (no process is
/// started) and writes the text beside the icon; following nil stops the reads and clears the text.
@MainActor
final class MenuBarLoadReadout {
    /// How often the readout reads this Mac's numbers.
    static let interval: Duration = .seconds(10)
    private var reading: Task<Void, Never>?
    /// The button the live reading writes to; a cancelled reading clears only a button no newer one follows.
    private weak var followed: NSStatusBarButton?

    /// Shows the readout on `button`, or stops it and clears the last button's text for nil.
    func follow(_ button: NSStatusBarButton?) {
        reading?.cancel()
        reading = nil
        followed = button
        guard let button else { return }
        button.imagePosition = .imageLeading
        button.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        // task-owner: this readout; cancelled by the next follow (nil when the setting turns off or the item hides)
        reading = Task { [weak self, weak button] in
            defer {
                if let button, self?.followed !== button {
                    button.title = ""
                    button.imagePosition = .imageOnly
                }
            }
            // wakeup-allow: load has no event; this loop wakes once per 10 s sleep while `app.menuBarLoad` (off by default) is on, and ends on cancel
            while !Task.isCancelled, let shown = button {
                shown.title = MenuBarMenuSpec.loadTitle(Self.sample()) ?? ""
                // wakeup-allow: one read every 10 s (3 s tolerance) while `app.menuBarLoad` is on; cancelled when it turns off or the item hides
                try? await Task.sleep(for: Self.interval, tolerance: .seconds(3))
            }
        }
    }

    /// This Mac's numbers now: the 1-minute load, its logical cores and the share of memory available.
    static func sample() -> MenuBarLoadSample {
        var loads = [Double](repeating: 0, count: 3)
        let load1 = getloadavg(&loads, 3) > 0 ? loads[0] : 0
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let available = sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) == 0 ? Double(level) / 100 : nil
        return MenuBarLoadSample(load1: load1, cores: max(1, ProcessInfo.processInfo.activeProcessorCount), availableRAM: available)
    }
}
