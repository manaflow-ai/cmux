#if os(iOS)
import SwiftUI

/// Engine A of the chat engines bench (`chat.engine` = A): UIKit collection view, compositional layout, diffable data source, heights measured off the main thread.
/// Its owner fills in `transcript`; nil shows the current engine.
enum EngineAEntry {
    @MainActor
    static func transcript(_ context: ChatEngineContext) -> AnyView? { EngineATranscript.make(context) }
}
#endif
