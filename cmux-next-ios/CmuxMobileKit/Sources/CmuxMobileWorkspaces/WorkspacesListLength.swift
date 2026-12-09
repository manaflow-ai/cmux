#if canImport(UIKit)
import CmuxMobileModel
import UIKit

/// Whose scroll indicator the Workspaces list shows, and over what. The list holds only the pages
/// of workspaces around the screen (`WorkspacesListPages`), so the system's indicator on the list
/// as it is shows the place in those pages, not in the whole list.
enum WorkspacesIndicatorMode: String, CaseIterable {
    /// The app draws the indicator, at the place in the whole list, and a finger on it scrolls
    /// the whole list (`WorkspacesScrollKnob`). The list keeps its pages and its length.
    case app
    /// The list is as long as all its rows: its layout keeps room for the rows of the pages it
    /// does not hold (`WorkspacesListLength`), and the pages under the screen come in the frame
    /// the screen reaches them. The indicator is the list's own, the system's: it is at the place
    /// in the whole list, and a finger on it scrolls the whole list, with nothing of the app's
    /// between the finger and the system's gesture.
    case length
    /// The system's, of an empty scroll view over the list that is as long as all the list's
    /// rows (`WorkspacesIndicatorProxy`): the system draws it and drags it, and the list keeps
    /// its pages and its length.
    case proxy
    /// The system's, on the list as long as its pages: the place in the pages held.
    case system

    static let standard: Self = .app

    /// What was chosen, whatever VoiceOver says: the developer switch where a build has it
    /// (`devswitch.workspaces.knob`: DEBUG and Demo builds, their benches and rigs), then cmux
    /// INTERNAL's own choice as this launch read it (Settings > Internal, `InternalSettings`),
    /// then `standard`.
    static var chosen: Self {
        if let mode = UserDefaults.standard.string(forKey: DevSwitches.keyPrefix + "workspaces.knob").flatMap(Self.init(rawValue:)) {
            return mode
        }
        return InternalSettings.launchWorkspacesIndicator.flatMap(Self.init(rawValue:)) ?? standard
    }

    /// The mode in use. With VoiceOver on, an indicator that is not the list's own gives way to
    /// the list's own: VoiceOver reads and adjusts that one.
    @MainActor static var current: Self {
        let mode = chosen
        if UIAccessibility.isVoiceOverRunning, mode == .proxy || mode == .app { return .system }
        return mode
    }
}

/// How long the whole Workspaces list is, from the pages it holds: one row's height for the rows
/// it does not hold (`row`), and with `WorkspacesIndicatorMode.length` the room the layout keeps
/// for them, before its first section and after its last (`room(forSection:)`).
///
/// The room is the layout's own spacing, so it costs nothing: no row, no cell, no item in the
/// data source. What the list holds, and what a change costs, still follows the pages.
///
/// The room moves every row the list holds, so it changes only inside an apply, which keeps the
/// rows on screen where they are: `want` says what the room should be, `commit` hands it to the
/// layout, and the layout reads it when it next asks for its sections (`laidOut`).
///
/// `row` is the mean of the heights the items held were measured at, over the rows among them
/// (so a title's or a group header's height counts toward the rows around it), taken once for a
/// text size and a width, from the first rows whose height is known (`forget`). The list is
/// then `row` times the rows it does not hold, plus the rows it holds, long: its length in
/// points stays when a page comes or goes, but for what the rows of that page differ from
/// `row` by. The system's drag of the indicator goes by the length the list had when the
/// finger took it, so a length that changed under it by a share of every row not held (the
/// mean taken again with each page) left the list where the finger had not put it. What the
/// rows held differ from `row` by moves the indicator at a page's turn by at most their share
/// of all the rows times that difference (a page of 100 rows a point off the measure, in
/// 10,000 rows of 61 pt: a tenth of a point of the track).
@MainActor
final class WorkspacesListLength {
    /// One row's height, for the rows the list does not hold. A guess until rows were measured.
    private(set) var row: CGFloat = WorkspacesListLength.guess
    private(set) var isMeasured = false
    /// The room the rows not held need, before the rows held and after them (points).
    private(set) var wanted: (before: CGFloat, after: CGFloat) = (0, 0)
    /// The room the layout is to keep (`commit`), and the room it last read.
    private(set) var kept: (before: CGFloat, after: CGFloat) = (0, 0)
    private(set) var laidOut: (before: CGFloat, after: CGFloat) = (0, 0)
    /// The sections of the snapshot the layout lays out (the last one carries the room after).
    var sections = 0
    /// Times the layout read the room, and times it had to be told to (tests, the bench).
    private(set) var reads = 0

    /// A plain row at the standard text size (two lines of text, 10 pt above and below).
    static let guess: CGFloat = 61

    /// Takes the measure from the items held whose height is known: their heights' `sum`, over
    /// the `rows` among them. Nothing known: the last measure stays. True when the measure changed.
    @discardableResult
    func measure(sum: CGFloat, rows: Int) -> Bool {
        guard rows > 0, sum > 0 else { return false }
        let mean = sum / CGFloat(rows)
        if isMeasured, abs(mean - row) < 0.01 { return false }
        row = mean
        isMeasured = true
        return true
    }

    /// What the heights follow changed (the text size, the list's width): the row is measured
    /// again from the rows at the new one. Until then the last measure stands in.
    func forget() {
        isMeasured = false
    }

    /// The room for `rowsBefore` rows before the rows held and `rowsAfter` after them.
    func want(rowsBefore: Int, rowsAfter: Int) {
        wanted = (row * CGFloat(max(0, rowsBefore)), row * CGFloat(max(0, rowsAfter)))
    }

    /// Whether the room wanted is further than `tolerance` from the room the layout keeps.
    func differs(by tolerance: CGFloat) -> Bool {
        abs(wanted.before - kept.before) > tolerance || abs(wanted.after - kept.after) > tolerance
    }

    /// The layout keeps the room wanted from its next pass on.
    func commit() {
        kept = wanted
    }

    /// The room the layout keeps around section `index`: before the first, after the last.
    func room(forSection index: Int) -> (top: CGFloat, bottom: CGFloat) {
        reads += 1
        var room: (top: CGFloat, bottom: CGFloat) = (0, 0)
        if index == 0 {
            room.top = kept.before
            laidOut.before = kept.before
        }
        if index == sections - 1 {
            room.bottom = kept.after
            laidOut.after = kept.after
        }
        return room
    }

    /// The layout has other room than the room it is to keep: it has not asked for its sections
    /// since `commit`. (With no section there is nothing to keep room around.)
    var isStale: Bool {
        guard sections > 0 else { return false }
        return abs(laidOut.before - kept.before) > 0.5 || abs(laidOut.after - kept.after) > 0.5
    }
}
#endif
