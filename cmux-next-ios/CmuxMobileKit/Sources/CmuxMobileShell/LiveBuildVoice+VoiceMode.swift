#if os(iOS)
import CmuxMobileVoice
import CmuxMobileWorkspaces
import SwiftUI

extension LiveBuildVoice {
    /// Live Build talks through the app's one voice mode, so the composer's voice button, a Chief
    /// call and Live Build never hold the microphone at once.
    static var voiceMode: LiveBuildVoice {
        LiveBuildVoice(
            start: { AgentVoiceMode.shared.start($0) },
            stop: { AgentVoiceMode.shared.stop() },
            pane: { source, compact, close in AnyView(AgentVoicePane(source: source, compact: compact, close: close)) }
        )
    }
}
#endif
