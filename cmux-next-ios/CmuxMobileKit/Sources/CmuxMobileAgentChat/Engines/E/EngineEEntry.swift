#if os(iOS)
import SwiftUI

/// Engine E of the chat engines bench (`chat.engine` = E): the Mac's agent chat (webviews acpmux) in a WKWebView with the native composer.
/// Its owner fills in `transcript`; nil shows the current engine.
enum EngineEEntry {
    @MainActor
    static func transcript(_ context: ChatEngineContext) -> AnyView? { nil }
}
#endif
