#if os(iOS)
import SwiftUI

/// Engine E of the chat engines bench (`chat.engine` = E): the Mac's agent chat (webviews acpmux) in a WKWebView with the native composer.
/// Its owner fills in `transcript`; nil shows the current engine.
enum EngineEEntry {
    @MainActor
    static func transcript(_ context: ChatEngineContext) -> AnyView? {
        // A build without the page's bundle (EngineEPage) shows the current engine.
        guard EngineEPage.root != nil else { return nil }
        // UIKit owns the safe areas and the keyboard here, as in the current engine.
        return AnyView(EngineETranscript(context: context).ignoresSafeArea())
    }
}
#endif
