import CoreGraphics
import Foundation

/// A group folding under its header, as one apply's motion (`ListApplyOptions.fold`): the slot under the header closes
/// (or opens) on a band whose top is the header's drawn bottom and whose height springs from the slot to zero (or back).
/// The rows the fold hides stay where they are, clipped by the band, and fade on `memberFade`; the rows it shows stand
/// at their places, clipped by the band, and fade in on `memberFade`. The rows below move with the band's edge.
public struct ListFold: Sendable {
    /// The header row's id.
    public var headerID: String
    public var collapsing: Bool
    /// The height the fold takes out or puts in under the header.
    public var slotHeight: Double
    /// Where the band starts below the header row's top (the header's drawn bottom edge); nil: the header row's height.
    public var top: Double?
    /// How the folding rows fade (out when collapsing, in when opening).
    public var memberFade: ListCurve
    /// The band's curve; nil: `ListMotion.move`, the rows' own.
    public var band: ListCurve?

    public init(headerID: String, collapsing: Bool, slotHeight: Double, top: Double? = nil, memberFade: ListCurve,
                band: ListCurve? = nil) {
        (self.headerID, self.collapsing, self.slotHeight, self.top) = (headerID, collapsing, slotHeight, top)
        (self.memberFade, self.band) = (memberFade, band)
    }
}

/// What one change knows of its own motion (`ListLayoutEngine.apply(_:animated:options:)`). Used by additive motion
/// (`ListMotion.additive`); the defaults change nothing.
public struct ListApplyOptions {
    /// When the change's springs start (the host's clock): the begin time its own animations use. Nil: the engine's now.
    public var begin: Double?
    public var fold: ListFold?
    /// Content tops of rows new to this snapshot that the host showed before outside the old one (a held window that
    /// moved): they move from there instead of entering.
    public var formerTops: [String: Double] = [:]
    /// Content tops of rows the old snapshot held and this one leaves out that the host still shows outside it (a held
    /// window the change pushed them out of): they move there, as they are, instead of leaving.
    public var laterTops: [String: Double] = [:]
    /// The snapshot's content insets, set after the old layout is read.
    public var insets: (top: Double, bottom: Double)?

    public init(begin: Double? = nil, fold: ListFold? = nil, formerTops: [String: Double] = [:],
                laterTops: [String: Double] = [:], insets: (top: Double, bottom: Double)? = nil) {
        (self.begin, self.fold, self.formerTops, self.laterTops, self.insets) = (begin, fold, formerTops, laterTops, insets)
    }
}

/// A row's additive motion: its offset from its slot, its opacity, its open height (an insert growing, a removal
/// shrinking) and the fold band that clips it.
struct RowTrack {
    var dy = ListTrack(0)
    var opacity = ListTrack(1)
    /// The clip's height from the row's drawn top; nil: no clip of its own.
    var height: ListTrack?
    /// The header whose fold band clips the row.
    var band: String?

    var isAnimating: Bool { dy.isAnimating || opacity.isAnimating || height?.isAnimating == true }

    /// Drops ended terms, an open height that reached its row's and a band that ended. Returns whether anything is left.
    mutating func prune(at time: Double, bands: [String: ListFoldBand]) -> Bool {
        dy.prune(at: time)
        opacity.prune(at: time)
        if var open = height {
            height = open.prune(at: time) ? open : nil
        }
        if let band, bands[band] == nil { self.band = nil }
        return isAnimating || band != nil
    }
}

/// A fold's band under its header: `top` below the header row's top, `height` springing.
struct ListFoldBand {
    var height: ListTrack
    var top: Double
}

/// One apply's view of the change, for `applyAdditive`.
struct AdditiveChange {
    var oldGeometry: ListLayoutEngine.Geometry
    var oldIndex: [String: Int]
    var oldItems: [ListItem]
    var newIndex: [String: Int]
    var begin: Double
    var fold: ListFold?
    var formerTops: [String: Double]
    var laterTops: [String: Double]
    /// Rows another motion owns (the lifted row, the one settling from a drop).
    var skipped: [String]
}

extension ListLayoutEngine {
    /// The fold's slot under its header (content coordinates) once its band is on.
    private struct FoldSlot {
        var fold: ListFold
        var slot: Range<Double>
        func holds(_ top: Double) -> Bool { slot.contains(top) }
    }

    /// Additive motion for an apply (`ListMotion.additive`): rows that moved add a term from where their model was;
    /// new rows fade in (growing from their run's top with `insertGrows`); removed rows fade where they were (closing to
    /// their run's top with `removeShrinks`); a fold's rows ride its band. Every term starts at `change.begin`.
    func applyAdditive(_ change: AdditiveChange) {
        let begin = change.begin, settle = motion.springSettle
        let range = visibleRange(offset: scroller.offset)
        let fold = foldSlot(change)
        var candidates = Set(lastDrawn.keys)
        for index in range { candidates.insert(items[index].row.id) }
        candidates.formUnion(rowTracks.keys)
        var runStarts: [Int: Int] = [:]
        for id in candidates {
            guard let index = change.newIndex[id], !change.skipped.contains(id) else { continue }
            let top = geometry.top(index)
            if let oldTop = change.oldIndex[id].map({ change.oldGeometry.top($0) }) ?? change.formerTops[id] {
                moveKept(id, by: oldTop - top, begin: begin, settle: settle)
            } else if range.contains(index) {
                var track = RowTrack()
                if let fold, !fold.fold.collapsing, fold.holds(top) {
                    // Shown by the fold: at its place, under the opening band.
                    track.band = fold.fold.headerID
                    track.opacity.restart(from: 0, to: 1, curve: fold.fold.memberFade, begin: begin, settle: settle)
                } else {
                    enter(&track, index: index, top: top, runTop: geometry.top(runStart(of: index, change, &runStarts)),
                          begin: begin, settle: settle)
                }
                keep(track, for: id)
            }
        }
        for id in lastDrawn.keys where change.newIndex[id] == nil {
            guard let display = cache[id], let old = change.oldIndex[id] else { continue }
            leave(id, display: display, old: old, change, fold: fold)
        }
        rowTracks = rowTracks.filter { change.newIndex[$0.key] != nil }
    }

    /// Starts the band of `change`'s fold and returns its slot.
    private func foldSlot(_ change: AdditiveChange) -> FoldSlot? {
        guard let fold = change.fold, fold.slotHeight > 0, let header = change.newIndex[fold.headerID] else { return nil }
        let top = fold.top ?? geometry.heights.height(header)
        let start = geometry.top(header) + top
        // A collapse turned mid-open carries on from the band drawn (its terms keep their part); an open starts closed,
        // as the rows it shows are new.
        var band = fold.collapsing ? bands[fold.headerID] ?? ListFoldBand(height: ListTrack(fold.slotHeight), top: top)
            : ListFoldBand(height: ListTrack(0), top: top)
        band.top = top
        band.height.add(to: fold.collapsing ? 0 : fold.slotHeight, curve: fold.band ?? motion.move, begin: change.begin,
                        settle: motion.springSettle)
        bands[fold.headerID] = band
        return FoldSlot(fold: fold, slot: start..<(start + fold.slotHeight))
    }

    /// A kept row whose model moved by `delta` (old top minus new): one more term, or under a travel cap one term from
    /// where it is drawn, capped (the sidebar's insert travel: its springs give way to the capped one).
    private func moveKept(_ id: String, by delta: Double, begin: Double, settle: Double) {
        var track = rowTracks[id] ?? RowTrack()
        if motion.travel == 0 {
            track.dy.set(0)
            track.height = nil
        } else if abs(delta) > 1e-9 {
            if let travel = motion.travel {
                func cap(_ value: Double) -> Double { min(max(value, -travel), travel) }
                let total = delta + track.dy.value(at: begin)
                let top = cap(total)
                if let open = track.height {
                    let bottom = cap(total + open.value(at: begin) - open.target)
                    var capped = ListTrack(open.target)
                    capped.add(delta: bottom - top, curve: motion.move, begin: begin, settle: settle)
                    track.height = capped
                }
                track.dy.set(0)
                track.dy.add(delta: top, curve: motion.move, begin: begin, settle: settle)
            } else {
                track.dy.add(delta: delta, curve: motion.move, begin: begin, settle: settle)
            }
        }
        keep(track, for: id)
    }

    /// A new row: it fades in on `insert` and, with `insertGrows`, opens from zero height at `runTop` (the top of its run
    /// of new rows), or under a travel cap from that close to its slot.
    private func enter(_ track: inout RowTrack, index: Int, top: Double, runTop: Double, begin: Double, settle: Double) {
        track.opacity.restart(from: 0, to: 1, curve: motion.insert, begin: begin, settle: settle)
        if motion.insertGrows {
            guard motion.travel != 0 else { return }
            let height = Double(items[index].row.motionHeight ?? CGFloat(geometry.heights.height(index)))
            let startTop = motion.travel.map { max(runTop, top - $0) } ?? runTop
            let startHeight = motion.travel.map { max(0, height - $0) } ?? 0
            track.dy.add(delta: startTop - top, curve: motion.insert, begin: begin, settle: settle)
            var open = ListTrack(height)
            open.add(delta: startHeight - height, curve: motion.insert, begin: begin, settle: settle)
            track.height = open
        } else if motion.insertOffset != 0 {
            track.dy.add(delta: Double(motion.insertOffset), curve: motion.insert, begin: begin, settle: settle)
        }
    }

    /// A removed row drawn last frame becomes a ghost: hidden by a collapse, it stays and fades under the closing band;
    /// otherwise it fades where it was and, with `removeShrinks`, closes to zero height at the top of its run.
    private func leave(_ id: String, display: ListRowDisplay, old: Int, _ change: AdditiveChange, fold: FoldSlot?) {
        let begin = change.begin, settle = motion.springSettle
        let oldTop = change.oldGeometry.top(old)
        var track = rowTracks[id] ?? RowTrack()
        var base = oldTop
        let shown = track.opacity.value(at: begin)
        if let later = change.laterTops[id] {
            // Still listed, out of the snapshot: it moves to its place as it is, and goes when it gets there.
            base = later
            track.dy.add(delta: oldTop - later, curve: motion.move, begin: begin, settle: settle)
            guard track.isAnimating else { return }
        } else if let fold, fold.fold.collapsing, fold.holds(oldTop) {
            track.band = fold.fold.headerID
            track.opacity.restart(from: shown, to: 0, curve: fold.fold.memberFade, begin: begin, settle: settle)
        } else {
            track.opacity.restart(from: shown, to: 0, curve: motion.remove, begin: begin, settle: settle)
            if motion.removeShrinks {
                // The run of rows the list no longer lists (a row only pushed out of the snapshot is not one).
                var first = old
                func gone(_ id: String) -> Bool { change.newIndex[id] == nil && change.laterTops[id] == nil }
                while first > 0, gone(change.oldItems[first - 1].row.id) { first -= 1 }
                base = change.oldGeometry.top(first)
                track.dy.add(delta: oldTop - base, curve: motion.remove, begin: begin, settle: settle)
                let height = Double(change.oldItems[old].row.motionHeight ?? display.height)
                var open = track.height ?? ListTrack(height)
                open.add(to: 0, curve: motion.remove, begin: begin, settle: settle)
                track.height = open
            } else if motion.removeOffset != 0 {
                base += Double(motion.removeOffset)
                track.dy.add(delta: -Double(motion.removeOffset), curve: motion.remove, begin: begin, settle: settle)
            }
        }
        ghosts.append(Ghost(id: id, display: display, contentY: base, track: track))
    }

    /// The first row of `index`'s run of rows new to the list (in neither the old snapshot nor `formerTops`).
    private func runStart(of index: Int, _ change: AdditiveChange, _ memo: inout [Int: Int]) -> Int {
        if let known = memo[index] { return known }
        func isNew(_ at: Int) -> Bool {
            let id = items[at].row.id
            return change.oldIndex[id] == nil && change.formerTops[id] == nil
        }
        var first = index
        while first > 0, isNew(first - 1) {
            if let known = memo[first - 1] { first = known; break }
            first -= 1
        }
        memo[index] = first
        return first
    }

    private func keep(_ track: RowTrack, for id: String) {
        var track = track
        if let open = track.height, !open.isAnimating { track.height = nil }
        rowTracks[id] = track.isAnimating || track.band != nil ? track : nil
    }

    // MARK: Frames

    /// Drops ended terms, bands and tracks (`advance`).
    func pruneTracks(at time: Double) {
        for (id, var band) in bands { bands[id] = band.height.prune(at: time) ? band : nil }
        for (id, var track) in rowTracks { rowTracks[id] = track.prune(at: time, bands: bands) ? track : nil }
    }

    /// An additive ghost after `time`, or nil once it has faded, or stopped (a row moved out of the snapshot,
    /// `laterTops`, which the snapshot does not hold there), with nothing clipping it any more.
    func pruneGhost(_ ghost: Ghost, at time: Double) -> Ghost? {
        guard var track = ghost.track else { return nil }
        let alive = track.prune(at: time, bands: bands)
        if !track.opacity.isAnimating, track.opacity.target <= 0 { return nil }
        guard alive else { return nil }
        var ghost = ghost
        ghost.track = track
        return ghost
    }

    /// Each fold band's rect in viewport points at `time`: from its header's drawn top plus its top, the list's width.
    func placeBands(offset: Double, at time: Double) -> [String: CGRect] {
        guard !bands.isEmpty else { return [:] }
        var rects: [String: CGRect] = [:]
        for (id, band) in bands {
            guard let index = indexByID[id] else { continue }
            let header = geometry.top(index) - offset + (rowMotion[id]?.dy.value ?? 0) + (rowTracks[id]?.dy.value(at: time) ?? 0)
            rects[id] = CGRect(x: 0, y: header + band.top, width: Double(width), height: max(0, band.height.value(at: time)))
        }
        return rects
    }

    /// A tracked row's clip at `time` (its drawn top `top`): its open height, within its fold's band.
    func clip(of track: RowTrack, top: Double, bands: [String: CGRect], at time: Double) -> CGRect? {
        var clip: CGRect?
        if let open = track.height {
            clip = CGRect(x: 0, y: top, width: Double(width), height: max(0, open.value(at: time)))
        }
        if let band = track.band, let rect = bands[band] {
            clip = clip.map { $0.intersection(rect) } ?? rect
        }
        if let shown = clip, shown.isNull { return CGRect(x: 0, y: top, width: 0, height: 0) }
        return clip
    }

    /// An additive ghost as `time` draws it, or nil when it is off screen.
    func placeGhost(_ ghost: Ghost, track: RowTrack, offset: Double, bands: [String: CGRect], at time: Double) -> ListVisibleRow? {
        let y = ghost.contentY + track.dy.value(at: time) - offset
        guard y + Double(ghost.display.height) > 0, y < viewportHeight else { return nil }
        var row = ListVisibleRow(
            id: ghost.id, index: nil, row: nil, display: ghost.display, origin: CGPoint(x: 0, y: y),
            opacity: CGFloat(track.opacity.value(at: time) * (previewedRows.contains(ghost.id) ? 0 : 1)), scale: 1,
            overrides: [:], fadingOut: [], hidden: [], isLifted: false, under: [])
        row.clip = clip(of: track, top: y, bands: bands, at: time)
        return row
    }
}
