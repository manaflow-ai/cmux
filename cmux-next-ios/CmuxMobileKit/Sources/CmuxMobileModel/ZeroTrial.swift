import Foundation
import os

/// Trial build only (`ios-next/zero-all`, never a PR). The `zero.fixes` switch sets each chat-zero
/// fix's own switch to the value that turns it on, and takes those back when it returns to `today`:
/// one flip tries the same build both ways. A fix's switch somebody picked by hand is left alone
/// while the trial is on. Each perf sample says which fixes were on (`fixesOn`), so the phone's
/// own numbers split by arm.
public enum ZeroTrial {
    /// Each fix's switch and the value that turns it on. A lane's fix is one line here.
    /// The order is each fix's bit in the samples' `zero.fixes` gauge: add at the end only.
    public static let fixes: [(name: String, value: String)] = [
        ("tabs.stillsOnOpen", "settled"),
        // `chat.rowText` = `picture` left the list on 2026-12-11 (its own switch still picks it): with it on, a
        // streaming paragraph is drawn on the main thread at each reveal (136 -> 206 ms of main CPU per streamed
        // second with the list on, about 41 of it this), page landings gain frames over 16 ms, and its memory
        // budget does not hold a fling. No sample with a fix on existed before this, so the bits below moved once.
        ("chat.cellFit", "cell"),
        ("chat.roomEdge", "glide"),
        ("chat.streamTail", "ahead"),
        ("chat.streamEnd", "ahead"),
        // Read once a launch (`RestFix`): these four apply from the next launch after the flip.
        ("tabs.stillsAtRest", "hold"),
        ("workspaces.pageReads", "listed"),
        ("workspaces.scopeRead", "once"),
        ("resources.diskRead", "away"),
        ("chat.openLand", "resting"),
        // Read once a launch.
        ("chat.nativeKinds", "sized"),
        ("chat.editedCard", "reserved"),
        ("chat.openArrival", "rise"),
        ("chat.openEmpty", "known"),
        // `chat.discloseRows` = `spring` left the list on 2026-12-11 (its own switch still picks it): one bench
        // run with only that switch on ended in UIKit's assertion in `dequeueConfiguredReusableCell` under
        // `reload()`'s reconfigure, just after a turn ended while "Worked for" lines were being tapped. Seen once
        // and its cause is not established; it comes back when that is. Still no sample with a fix on, so the
        // bits below moved once more.
        ("chat.relayoutHold", "reader"),
        ("chat.readerClamp", "live"),
        // Read once a launch. `frame` only pays with `tabs.stillsOnOpen` at `settled` (above).
        ("tabs.pageInsets", "placed"),
        ("shell.tabBarApply", "frame"),
        // The composer of a chat that opens is placed by how its history came, and the stack takes the list's
        // content height before it places: the rows do not ride the composer's collapse (40 to 47 pt) at an open.
        ("chat.stackStill", "on"),
        // `chat.reload` = `tail` left the list on 2026-12-11 (its own switch still picks it): an independent
        // pass of its reload check found the tail reload's rows differing from a whole reload's in two mid-stream
        // cases its first check had not covered (a disclosure opened above the stream, 1 of 411 checked; a scrub
        // with the scroll indicator, 1 of 545), one run each on a loaded host. Wrong rows are worse than today, so
        // it stays out until those two are explained. It was the last pair, so no other fix's bit moved.
    ]

    static let appliedKey = "cmuxMobile.zeroTrial.applied"
    private static let last = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// Which fixes are on now (their switch at its fix value), one bit a fix in `fixes`' order
    /// (1 = the first). 0 is today's behavior. A fix picked by hand counts too.
    public static func fixesOn(in defaults: UserDefaults = .standard) -> Int {
        var bits = 0
        for (index, fix) in fixes.enumerated() where defaults.string(forKey: DevSwitches.key(fix.name)) == fix.value {
            bits |= 1 << index
        }
        return bits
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
        if pick == "all" {
            // A fix that left the list after an earlier build's trial set it goes back to today's behavior:
            // without this, a phone that had the trial on keeps that fix on with no bit to show it.
            let listed = Set(fixes.map { $0.name })
            for name in before.subtracting(listed) { defaults.removeObject(forKey: DevSwitches.key(name)) }
            let fresh = fixes.filter { defaults.object(forKey: DevSwitches.key($0.name)) == nil }
            let applied = before.intersection(listed).union(fresh.map { $0.name })
            // The record before the switches: a launch cut short between the two leaves a name with no stored
            // switch (harmless), never a stored switch no record names, which `today` would leave on as a
            // hand pick.
            if applied != before { defaults.set(applied.sorted(), forKey: appliedKey) }
            for fix in fresh { defaults.set(fix.value, forKey: DevSwitches.key(fix.name)) }
        } else {
            for name in before { defaults.removeObject(forKey: DevSwitches.key(name)) }
            if !before.isEmpty { defaults.set([String](), forKey: appliedKey) }
        }
    }
}
