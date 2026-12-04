#if os(iOS)
import SwiftUI

/// Engine C of the chat engines bench (`chat.engine` = C): SwiftUI ScrollView + LazyVStack with per-row observable models.
/// Its owner fills in `transcript`; nil shows the current engine.
enum EngineCEntry {
    @MainActor
    static func transcript(_ context: ChatEngineContext) -> AnyView? {
        // One transcript per store: a tab whose session is replaced shows the new chat from its own model.
        AnyView(EngineCTranscript(context: context).id(ObjectIdentifier(context.store)))
    }
}
#endif
