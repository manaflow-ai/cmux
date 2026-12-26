import Foundation

extension ListLayoutEngine {
    /// Row `id` laid out for the state it has now less `removed`: the cached display when it is for that state,
    /// otherwise a layout made here and not installed. A state set since the last frame (a press let go as a lift
    /// begins) shows in it before the next frame draws, and a held row's preview can be drawn without its press
    /// (`.pressed`), as a collection view's lift takes its cell unhighlighted.
    public func display(_ id: String, without removed: ListRowState = []) -> ListRowDisplay? {
        guard let index = indexByID[id] else { return nil }
        let row = items[index].row
        var layoutContext = self.context(for: row)
        if layoutContext.state.isDisjoint(with: removed), let cached = cachedDisplay(id) { return cached }
        layoutContext.state.subtract(removed)
        return Self.layout(row, presenter: presenter, context: layoutContext)
    }
}
