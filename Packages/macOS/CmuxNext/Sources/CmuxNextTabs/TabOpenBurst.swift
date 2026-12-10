import AppKit
import CmuxNextDesign
import QuartzCore

/// New tabs that come in a run (a held Cmd-T, a script's burst): the first opens the Chrome way, every one after it
/// lands at once.
///
/// A held key makes a new tab every 30 to 80 ms; the open's tween is 200 ms. Each open gave every tab of the strip a
/// new target, so every tab re-timed and moved on every key and never came to rest, the new tab came in at no width
/// on the last tab's edge (cut, a few letters), and a strip that scrolls slid on every key. Moves stacked on moves
/// whose model had moved under them could also draw a tab wider than its widest. A tab that comes while an earlier
/// open still moves (or within one open of a tab that came at once) is now placed at its slot whole, selected, and
/// every move in flight on the strip ends where its target is, in the same frame: the strip shows its final state on
/// each key, edge to edge, and stops with the key. A single new tab, and the first of a run, open as before.
/// Kept by the strip's move clock (`TabMoveClock.openBurst`).
struct TabOpenBurst {
    /// The generation of the last open that moved (`TabStripMove.generation`).
    var openGeneration: Int?
    /// When that open's tween ends (media time): a later move counts in the run only if it began before then.
    var openEnds: CFTimeInterval = 0
    /// When the last tab of a run came at once (media time).
    var landedAt: CFTimeInterval?

    init(landedAt: CFTimeInterval? = nil) { self.landedAt = landedAt }

    /// The open `move` began.
    init(opened move: TabStripMove) {
        openGeneration = move.generation
        openEnds = move.begin + move.duration(closing: false)
    }

    /// Whether the tabs a sync adds to `strip` land at once as a run (they would open the Chrome way): then every move
    /// in flight ends at its target now, and the run goes on for one more open.
    @MainActor
    static func landsInRun(_ strip: TabStripView, animated: Bool) -> Bool {
        guard animated, strip.drag == nil, strip.pendingDrop == nil, opensInRun(strip) else { return false }
        endMovesInFlight(strip)
        strip.moveClock.openBurst = TabOpenBurst(landedAt: CACurrentMediaTime())
        return true
    }

    /// `move`, noted as the open of a run's first tab when `opens` (the sync adds tabs that open the Chrome way).
    @MainActor
    static func note(_ move: TabStripMove?, opens: Bool, in strip: TabStripView) -> TabStripMove? {
        if opens, let move { strip.moveClock.openBurst = TabOpenBurst(opened: move) }
        return move
    }

    /// Whether a new tab now comes in a run: the strip move of the open before it (or a later move that began while it
    /// ran and took it over) is still in flight on a tab, or the tab before it came at once less than one open ago.
    @MainActor
    static func opensInRun(_ strip: TabStripView, now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        let burst = strip.moveClock.openBurst
        if let landed = burst.landedAt, now - landed < Motion.tabs.duration(MotionTween.tabOpen, in: strip.window) { return true }
        guard let generation = burst.openGeneration else { return false }
        return strip.cells.values.contains { cell in
            let layer = cell.layer
            return (layer.animationKeys() ?? []).contains { key in
                guard key.hasPrefix(TabStripMove.keyPrefix), !key.hasSuffix(TabStripMove.scrollSuffix),
                      let number = Int(key.dropFirst(TabStripMove.keyPrefix.count).prefix { $0 != "." }), number >= generation,
                      let animation = layer.animation(forKey: key) else { return false }
                let begin = layer.convertTime(animation.beginTime, to: nil)
                return begin + animation.duration > now && (number == generation || begin < burst.openEnds)
            }
        }
    }

    /// Ends every strip move in flight on `strip` where its target is: cells, chips, group bands, the + and the scroll.
    /// The parts that followed a tab's width path are laid out at rest.
    @MainActor
    static func endMovesInFlight(_ strip: TabStripView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var layers = [strip.scrollProbe, strip.pinnedDivider] + strip.cells.values.map(\.layer) + strip.groups.chips.values.map(\.layer)
        layers += strip.groups.bands.values.flatMap { [$0.washLayer, $0.lineLayer] }
        layers += [strip.newTabButton.layer, strip.newTabMenuButton.layer].compactMap { $0 }
        for layer in layers { TabStripMove.cancel(layer) }
        for cell in strip.cells.values where cell.innerPath != nil { cell.layoutLayers() }
    }
}
