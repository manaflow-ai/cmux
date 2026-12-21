#if os(iOS)
import CmuxMobileModel
import CmuxMobileRealtime
import CmuxTabsKit
import SwiftUI

extension WorkspaceTabsSource {
    static let liveBuildItemID = "chat.liveBuild"

    /// Live Build on an agent chat, while voice mode is offered (`UnfinishedFeature.voice`: never in Release).
    func liveBuildItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard liveBuildVoice != nil, AgentVoiceLauncher.shared.isAvailable else { return [] }
        return [TabsKitMenuItem(id: Self.liveBuildItemID, title: LiveBuildText.title, systemImage: "waveform.badge.mic") { [weak self] in
            self?.startLiveBuild(tab.id)
        }]
    }

    func startLiveBuild(_ id: String) {
        dismissKeyboard()
        liveBuild = LiveBuildModel(source: self, tabID: id)
    }
}

/// Presents Live Build over the workspace.
struct LiveBuildCover: ViewModifier {
    let source: WorkspaceTabsSource

    func body(content: Content) -> some View {
        content.fullScreenCover(item: Binding(get: { source.liveBuild }, set: { source.liveBuild = $0 })) { model in
            if let voice = source.liveBuildVoice {
                LiveBuildScreen(model: model, voice: voice, close: { source.liveBuild = nil })
            }
        }
    }
}
#endif
