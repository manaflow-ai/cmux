/// Which live pages the page stage keeps in the window, keeps built out of it, or lets go
/// (`PageStageController.setPages`). A page in the row is in the window. A page that left the row
/// leaves the window at once: nothing of it lays out, draws or reaches a commit while the page
/// zooms or the grid shows (a strip neighbour's streaming chat laid out under every commit of a
/// Done flight while it stayed mounted, told only to pause). It stays built while the row may bring
/// it back (`keep`: the active page's strip neighbours), so it returns as it was; else it goes.
struct PageHosts<ID: Hashable>: Equatable {
    /// Built pages, and which of them are in the window.
    private(set) var built: Set<ID> = []
    private(set) var attached: Set<ID> = []

    struct Change: Equatable {
        var build: [ID] = []
        var attach: [ID] = []
        var detach: [ID] = []
        var drop: [ID] = []
    }

    /// The row is now `row` (in order); `keep` may come back. Returns what to do, in the order:
    /// detach, drop, build, attach.
    mutating func update(row: [ID], keep: Set<ID>) -> Change {
        var change = Change()
        let listed = Set(row)
        for id in attached where !listed.contains(id) {
            change.detach.append(id)
        }
        attached.subtract(change.detach)
        for id in built where !listed.contains(id) && !keep.contains(id) {
            change.drop.append(id)
        }
        built.subtract(change.drop)
        for id in row {
            if !built.contains(id) {
                change.build.append(id)
                built.insert(id)
            }
            if !attached.contains(id) {
                change.attach.append(id)
                attached.insert(id)
            }
        }
        return change
    }
}
