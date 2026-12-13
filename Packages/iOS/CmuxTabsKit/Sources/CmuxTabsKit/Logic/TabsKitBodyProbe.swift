#if DEBUG
import Foundation

/// DEBUG builds only: tells a bench each time one of the tabs screen's large bodies runs
/// (`TabsScreen`, `PagedTabStrip`, `TabOverview`), so a page at rest can be shown to run none.
/// Nothing but a nil check while no bench listens.
public struct TabsKitBodyProbe {
    public init() {}
    @MainActor public static var onBody: ((String) -> Void)?

    @MainActor static func note(_ name: String) { onBody?(name) }

    /// The inputs a body ran with, in order (the open bench's trace of a page's insets).
    @MainActor public static var onInputs: ((String) -> Void)?

    @MainActor static func inputs(_ text: @autoclosure () -> String) {
        if let onInputs { onInputs(text()) }
    }
}
#endif
