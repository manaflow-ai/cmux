#if os(iOS)
import SwiftUI

/// Engine C of the chat engines bench (`chat.engine` = C): SwiftUI ScrollView + LazyVStack with per-row observable models.
/// Its owner fills in `transcript`; nil shows the current engine.
enum EngineCEntry {
    @MainActor
    static func transcript(_ context: ChatEngineContext) -> AnyView? { nil }
}
#endif
