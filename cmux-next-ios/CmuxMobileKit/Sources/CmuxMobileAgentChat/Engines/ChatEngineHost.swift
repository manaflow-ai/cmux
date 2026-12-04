#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// Everything the agent chat's transcript is built from, for an engine of the chat engines bench
/// (`chat.engine`, ``DevSwitch/chatEngine``). The current engine (`ChatTranscriptRepresentable`) is
/// built from exactly these, so a candidate engine gets the same store, the same composer and the same
/// jump-to-bottom button.
@MainActor
struct ChatEngineContext {
    /// The chat's records, turns and actions (one store per chat; engines never fork it).
    let store: AgentChatStore
    /// The chat's view state: following the bottom, the jump button's visibility, find, the
    /// composer's measured height (`stackHeight`, `stackMaxY`) and focus, routes.
    let surface: AgentChatSurface
    /// `.owned`: the pushed chat; the engine places `dock` (the composer stack) on the keyboard
    /// itself. `.external`: a workspace tab; the tab's accessory draws the composer and the engine
    /// keeps its last row above `surface.stackMaxY`.
    let placement: ChatDockPlacement
    /// A tab's status bar inset (nil: the pushed chat's navigation bar safe area).
    let topInset: CGFloat?
    /// Finger travel while the person drags the transcript (positive: finger down), for the tab chrome.
    let onUserScroll: ((CGFloat) -> Void)?
    /// Sets a row context's actions (open a diff or a file, attachments). Call it on every
    /// `ChatRowContext` the engine's rows use, as the current engine does.
    let configureRows: (ChatRowContext) -> Void
    /// The empty chat's state, centered between the header and the composer.
    let empty: AnyView
    /// The composer stack (`AgentChatBottomStack`) for `.owned`; nil for `.external`.
    let dock: AnyView?
    /// The jump-to-bottom circle (`AgentChatJumpButton`): shown by `surface.showJump`, tapping it
    /// calls `surface.scrollToBottom()`, which reaches the engine through `surface.scroller`.
    let jump: AnyView

    /// Whether the engine draws the composer (`dock`) itself.
    var ownsComposer: Bool { placement == .owned }
}

/// The `chat.engine` dispatch: which transcript the agent chat shows.
@MainActor
enum ChatEngines {
    /// The switch's value in effect: always `current` in a Release build.
    static func selected(_ stored: String) -> String {
        #if DEBUG
        return DevSwitch.chatEngine.allows(stored) ? stored : DevSwitch.chatEngine.defaultValue
        #else
        return DevSwitch.chatEngine.defaultValue
        #endif
    }

    /// The candidate engine's transcript, or nil for the current engine (`current`, or an engine
    /// that is not built in yet).
    static func transcript(_ engine: String, _ context: ChatEngineContext) -> AnyView? {
        switch selected(engine) {
        case "A": return EngineAEntry.transcript(context)
        case "B": return EngineBEntry.transcript(context)
        case "C": return EngineCEntry.transcript(context)
        case "D": return EngineDEntry.transcript(context)
        case "E": return EngineEEntry.transcript(context)
        default: return nil
        }
    }
}
#endif
