import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation

// The operations of `SidebarReloadEquivalenceTests` made of several steps: a batch in one set, several sets before one
// render, a row patch between a set and its render, a change held under the pointer and let go at rest, a change
// during a scroll, a change during an animated reload, and a change under a filter or a grouping. Each step goes
// through the entry point the App uses; the ones that check part way return that check's failure.
extension ReloadEquivHarness {
    /// A batch: several edits of the document, shown by one set and one render.
    func batch() {
        var notes: [String] = []
        for _ in 0..<(2 + random.below(5)) {
            if let done = randomEdit() { notes.append(done) }
        }
        // A set may carry a row's new content with its structural changes.
        if random.chance(30), let place = pickRow(), var ws = doc.workspace(at: place) {
            ws.title = "\(ws.title) +"
            doc.setWorkspace(ws, at: place)
            notes.append("\(ws.id) retitled in the same set")
        }
        setAndRender()
        note = "one set: " + notes.joined(separator: "; ")
    }

    /// Several sets before one render: the list sees only the last one, never the sets between (the missed-sets case).
    func missedSets() {
        var notes: [String] = []
        for _ in 0..<(2 + random.below(3)) {
            if let done = randomEdit() { notes.append(done) }
            set()
        }
        render()
        note = "sets before one render: " + notes.joined(separator: " | ")
    }

    /// A row patch between a set and its render (cmux#76974's case): the model holds the set, the list still shows
    /// the rows from before it, and a row's content arrives: the row the set just listed six times in ten, else any row.
    func patchBeforeRender() {
        lastRow = nil
        let done = randomEdit() ?? "no edit"
        set()
        let target = random.chance(60) ? lastRow.flatMap { doc.place(of: $0) } : nil
        let kind: ReloadEquivKind = random.chance(50) ? .contentHeight : random.chance(50) ? .contentTitle : .activityFlip
        let patched = patch(kind, at: target) ?? "no patch"
        render()
        note = "a set (\(done)), then before its render: \(patched)"
    }

    /// A held change let go at rest (the calm hold): with the pointer over the rows a change nobody asked for waits
    /// (`showModelChange`), more changes arrive while it waits (a set, a row patch, a fold by the header), then the
    /// pointer leaves the rows and the list shows all of it in one step.
    func heldRelease() async -> String? {
        pointerOverRows = true
        defer { pointerOverRows = false }
        note = "pointer over the rows: " + structuralEdit()
        set()
        sidebar.renderNow()
        let held = list.holdsModelChange
        if held { holds += 1 }
        note += " (held=\(held))"
        // While it waits the list shows the rows from before the set: their index and their views agree with those.
        if let failure = await verify("while the change waits") { return failure }
        if random.chance(60) {
            note += "; " + (randomEdit() ?? "no edit")
            set()
            sidebar.renderNow()
        }
        if random.chance(40), let patched = patch(random.chance(50) ? .contentHeight : .unreadFlip) { note += "; " + patched }
        if random.chance(30), let folded = fold(to: random.chance(50)) {
            note += "; " + folded
            sidebar.renderNow()
        }
        if let failure = await verify("after more changes while it waits") { return failure }
        pointerOverRows = false
        list.releaseHeldModelChangeIfPointerLeft() // the pointer left the rows (`mouseExited`)
        render()
        note += "; let go at rest"
        return nil
    }

    /// A change during a scroll, let go at rest: the pointer is over the rows while the wheel turns, so the change
    /// waits; the scroll goes on over the rows from before it (rows realize and leave against the held layout), a
    /// second change may arrive, and the list shows them when the scroll has ended and the pointer left.
    func scrollHold() async -> String? {
        pointerOverRows = true
        defer { pointerOverRows = false }
        note = "during a scroll: " + structuralEdit()
        set()
        sidebar.renderNow()
        let held = list.holdsModelChange
        if held { holds += 1 }
        note += " (held=\(held)); " + scroll(near: true)
        if let failure = await verify("scrolled while the change waits") { return failure }
        if random.chance(50) {
            note += "; " + (randomEdit() ?? "no edit")
            set()
            sidebar.renderNow()
        }
        note += "; " + scroll(near: true)
        if let failure = await verify("scrolled again") { return failure }
        pointerOverRows = false
        list.releaseHeldModelChangeIfPointerLeft() // at rest: the scroll ended and the pointer left the rows
        render()
        note += "; let go at rest"
        return nil
    }

    /// A change arriving during an animated reload: the user's own change moves rows on the spring (`noteUserIntent`,
    /// then a set), and a second set lands before that motion ends: the user's too, or nobody's (it shows in one step
    /// under the first's motion). The motion is real: Reduce Motion is off for this operation only.
    func animatedThenSet() async -> String? {
        Motion.reduceMotionOverride = false
        render() // what the motion setting itself redraws, before the change under test
        defer {
            Motion.reduceMotionOverride = true
            now = now.advanced(by: .seconds(5)) // past `userIntentWindow`: the operations after this one are nobody's
            render()
        }
        note = "motion on"
        if let failure = await verify("with motion on") { return failure }
        model.noteUserIntent()
        note += "; by the user: " + (randomEdit() ?? "no edit")
        set()
        sidebar.renderNow()
        let byUser = random.chance(50)
        if !byUser { now = now.advanced(by: .seconds(5)) }
        note += "; before that motion ends, by \(byUser ? "the user" : "nobody"): " + (randomEdit() ?? "no edit")
        set()
        sidebar.renderNow()
        // Mid-motion the layout and its index are the model's already; the row views are still on their way, so they
        // are checked once the motion is over.
        if let failure = await verify("mid-motion", settled: false) { return failure }
        return await verify("after the motion")
    }

    /// Filter on, a change under the filter (an edit in a set, or a row's content: the model refuses the patch of a
    /// listed row while filtering and the App sets), filter off.
    func filterCycle() async -> String? {
        let query = random.pick(ReloadEquivDoc.words) ?? "api"
        defer {
            if !model.filterText.isEmpty {
                model.filterText = ""
                render()
            }
        }
        model.filterText = query
        render()
        note = "filter \"\(query)\" on"
        if let failure = await verify("filter on") { return failure }
        if random.chance(50) {
            note += "; " + (randomEdit() ?? "no edit")
            set()
        } else {
            note += "; " + (patch(random.chance(50) ? .contentTitle : .contentHeight) ?? "no patch")
        }
        render()
        if let failure = await verify("a change under the filter") { return failure }
        note += "; filter off"
        return nil
    }

    /// A group-by change (Group by Folder seven times in ten, else Projects and Recents), a change under it, and back
    /// to no grouping. Under Group by Folder half the changes move a row to another folder: its patch moves rows, so
    /// the model refuses it and the App sets.
    func groupByCycle() async -> String? {
        let byFolder = random.chance(70)
        defer {
            sidebar.design.sidebarSections.groupBy = .none
            render()
        }
        if byFolder {
            sidebar.design.sidebarSections.groupBy = .folder
        } else {
            sidebar.design.sidebarSections.groupBy = .recents
        }
        render()
        note = "group by \(byFolder ? "folder" : "recents") on"
        if let failure = await verify("grouping on") { return failure }
        if byFolder, random.chance(50), let place = pickRow(), var ws = doc.workspace(at: place) {
            let others = ReloadEquivDoc.folders.filter { $0 != ws.folder }
            ws.folder = others[random.below(others.count)]
            doc.setWorkspace(ws, at: place)
            let taken = model.patchWorkspaces([ws])
            if !taken { set() }
            note += "; \(ws.id) moves to folder \(ws.folder ?? "none")" + (taken ? "" : " (patch refused: set)")
        } else if random.chance(50) {
            note += "; " + (randomEdit() ?? "no edit")
            set()
        } else {
            note += "; " + (patch(random.chance(50) ? .contentHeight : .activityFlip) ?? "no patch")
        }
        render()
        if let failure = await verify("a change under the grouping") { return failure }
        note += "; grouping off"
        return nil
    }
}
