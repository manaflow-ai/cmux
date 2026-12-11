import Foundation

extension DevSwitch {
    /// How far the chat open warm-up's off-main step goes into each view type
    /// (CmuxMobileAgentChat `ChatOpenWarmUp`, `ChatWarmTypes`; it acts only while `chat.openWarm`
    /// is not `off`). `bodies`: today's: each listed view's body type is made. `deep`: every type
    /// inside each body type too (generic arguments, tuple elements, stored fields, the bodies of
    /// the views and modifiers found there), each asked the conformances SwiftUI asks when it
    /// first builds the view, so the runtime's answers are cached before the main thread asks.
    /// Read once a launch.
    public static let chatOpenWarmTypes = DevSwitch("chat.openWarmTypes", title: "Chat Open Warm-Up Types", default: "bodies", [
        "bodies": "Each listed view's body type",
        "deep": "Every type inside them too",
    ])
}
