import Foundation

extension DevSwitch {
    /// Whether a chat's rows stand still while its composer takes its place as the chat opens.
    /// `on` (the default since 2026-12-16): the composer is placed by how the first turns came
    /// (`AgentChatStore.openedOnHistory`), and a frame of the stack's height takes the list's content
    /// height first (`ChatStackStill`). `off` (the old way): the composer of a chat that opens on its
    /// history is placed collapsed at once only when the history is still the store's newest change
    /// as the composer's view updates; an event in between (the history's own `historyLoading`) makes
    /// it collapse on its spring, a chat on its newest row rides the stack down 47 pt over about half
    /// a second, and a frame of that spring that lands between the list's reload and its layout pass
    /// places the rows against the content's old height (2,449 pt off, then risen back over 12 frames).
    public static let chatStackStill = DevSwitch("chat.stackStill", title: "Chat Rows Still as the Composer Settles", default: "on", [
        "on": "Composer placed by how the history came; stack frames use the list's height now",
        "off": "Composer placed by the newest change; stack frames use the last laid-out height",
    ])
}
