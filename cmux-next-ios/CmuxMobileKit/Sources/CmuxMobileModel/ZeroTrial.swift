import Foundation
import os

/// Trial build only (`ios-next/zero-all`, never a PR). The `zero.fixes` switch sets each chat-zero
/// fix's own switch to the value that turns it on, and takes those back when it returns to `today`:
/// one flip tries the same build both ways. A fix's switch somebody picked by hand is left alone
/// while the trial is on. Each perf sample says how many fixes were on (`fixesOn`), so the phone's
/// own numbers split by arm.
public enum ZeroTrial {
    /// Each fix's switch and the value that turns it on. A lane's fix is one line here.
    public static let fixes: [(name: String, value: String)] = [
        ("tabs.stillsOnOpen", "settled"),
    ]

    static let appliedKey = "cmuxMobile.zeroTrial.applied"
    private static let last = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// How many fixes are on now (their switch at its fix value). 0 is today's behavior.
    public static func fixesOn(in defaults: UserDefaults = .standard) -> Int {
        var count = 0
        for fix in fixes where defaults.string(forKey: DevSwitches.key(fix.name)) == fix.value { count += 1 }
        return count
    }

    /// Once at a DEBUG launch: applies the pick (a build that gained a fix turns it on too), then
    /// follows each change of it.
    public static func start() {
        sync(force: true)
        _ = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in
            ZeroTrial.sync(force: false)
        }
    }

    /// Sets or takes back the fixes' switches when the pick changed (`force`: whatever it was).
    /// Its own writes post the same notification: the pick is unchanged by then, so they end here.
    static func sync(force: Bool) {
        let defaults = UserDefaults.standard
        let pick = DevSwitch.zeroFixes.current(in: defaults)
        let changed = last.withLock { seen -> Bool in
            guard force || seen != pick else { return false }
            seen = pick
            return true
        }
        guard changed else { return }
        let before = Set(defaults.stringArray(forKey: appliedKey) ?? [])
        var applied = before
        if pick == "all" {
            for fix in fixes {
                let key = DevSwitches.key(fix.name)
                if defaults.object(forKey: key) == nil {
                    defaults.set(fix.value, forKey: key)
                    applied.insert(fix.name)
                }
            }
        } else {
            for name in before { defaults.removeObject(forKey: DevSwitches.key(name)) }
            applied = []
        }
        if applied != before { defaults.set(applied.sorted(), forKey: appliedKey) }
    }
}
