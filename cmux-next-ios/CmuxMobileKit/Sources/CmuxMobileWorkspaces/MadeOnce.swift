/// A value made in a view's first body pass and kept for the view's life (hold it in `@State`).
/// A `State` initial value is made again each time the parent redraws the view, then dropped; a
/// sheet's list reads its first page as it is made, so it is made once, when the sheet first draws.
@MainActor
final class MadeOnce<Value> {
    private var value: Value?

    func callAsFunction(_ make: () -> Value) -> Value {
        if let value { return value }
        let made = make()
        value = made
        return made
    }
}
