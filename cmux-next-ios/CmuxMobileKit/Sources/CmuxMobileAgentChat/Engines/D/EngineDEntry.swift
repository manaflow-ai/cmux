#if os(iOS)
import SwiftUI

/// Engine D of the chat engines bench (`chat.engine` = D): one TextKit 2 document for the whole transcript, laid out by viewport.
/// Its owner fills in `transcript`; nil shows the current engine.
enum EngineDEntry {
    @MainActor
    static func transcript(_ context: ChatEngineContext) -> AnyView? { EngineDTranscript.make(context) }
}
#endif
