#if os(iOS)
import SwiftUI

/// Engine B of the chat engines bench (`chat.engine` = B): a hand-rolled list (UIScrollView) with manual frames, its own recycling and text drawn off the main thread.
/// Its owner fills in `transcript`; nil shows the current engine.
enum EngineBEntry {
    @MainActor
    static func transcript(_ context: ChatEngineContext) -> AnyView? {
        // UIKit owns the safe areas and the keyboard (the controller docks the composer to the keyboard guide).
        AnyView(EngineBTranscript(context).ignoresSafeArea())
    }
}
#endif
