import CmuxNextCompat
import Foundation
import Observation

/// Read by every row mapping of `SidebarRowFeed` under its observation;
/// writing it fires (and so removes) that observation.
@Observable
final class SidebarRowWatchCancel {
    var epoch: UInt64 = 0
}

/// Read by the structural pass once (``SidebarRowFeed/lists(_:rule:)``); moves when a workspace's listing flips.
@Observable
final class SidebarListingFlips {
    var epoch: UInt64 = 0
}

extension SidebarRowFeed {
    /// Runs one flush later. The app hands the display frame (`FrameBatcher`): the row patches of
    /// a frame then land in that frame's display-link callback, beside the scroll's own update, so
    /// the frame has one commit (a main-actor task ran them between frames, a second commit that
    /// delayed the next frame's scroll update: scroll hitches with ticking rows, perf round 2).
    public typealias Schedule = (@escaping @MainActor @Sendable () -> Void) -> Void

    /// One row the feed maps and observes, and where the last pass kept it.
    final class Entry {
        var make: Make
        /// The last mapped row; each write moves `revision` and lands in the kept section that holds the row.
        var row: SidebarWorkspace { didSet { revision &+= 1; kept?.rows[keptAt] = row } }
        /// The section a pass kept the row in (``keep(_:asked:owners:)``), and the row's place there.
        var kept: SidebarKeptRows?, keptAt = 0
        /// The model the pass listed the row for when it kept that section (the bridge's workspace object). The row's
        /// mapping holds the model, so no other model has its address while this entry maps it.
        var owner: ObjectIdentifier?
        /// Moves with every write of `row`.
        var revision: UInt64 = 0
        /// The `revision` of the row the last pass got from `row(_:machine:make:)` (`fill` writes the row only
        /// when it moved since); `.max` for a stub, which `fill` always writes.
        var namedRevision: UInt64 = .max
        /// The row's mapping has its observations armed (none fired since it mapped).
        var armed = false
        /// One of its observations fired and another may still be registered (a batched row observes its stage
        /// and its finish apart): the next `disarm` fires the cancel signal to drop it.
        var lingering = false
        /// The armed observation's generation; a callback of an older one is stale.
        var generation: UInt64 = 0
        let cancel = SidebarRowWatchCancel()
        /// Its last map got no row (its batch could not run): nothing it read may tell it to map again.
        var unmapped = false
        /// The pass that last named the row.
        var pass: UInt64
        /// No pass names the row now and `keeps` held it: nothing draws it, so a change marks it and maps nothing.
        var parked = false

        init(make: Make, row: SidebarWorkspace, pass: UInt64) {
            self.make = make
            self.row = row
            self.pass = pass
        }
    }

    /// Whether one workspace lists (``lists(_:rule:)``), observed apart from the structural pass.
    @MainActor final class Listing {
        var value: Bool
        var rule: () -> Bool
        /// What the rule read changed since it last ran: the next pass or check runs it again.
        var stale = false
        /// The rule's observation is armed.
        var armed = false
        /// The armed observation's generation; a callback of an older one is stale.
        var generation: UInt64 = 0
        let cancel = SidebarRowWatchCancel()
        let tracking = SingleArmedTracking()
        /// The pass that last asked.
        var pass: UInt64
        /// No pass asks now and `keeps` held it: a change marks it stale and wakes nothing.
        var parked = false

        init(value: Bool, rule: @escaping () -> Bool, pass: UInt64) {
            self.value = value
            self.rule = rule
            self.pass = pass
        }
    }
}
