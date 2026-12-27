#if os(iOS)
import CmuxMobileModel
import CmuxMobileRealtime
import CmuxTabsKit

extension WorkspaceTabsSource {
    static let liveBuildItemID = "chat.liveBuild"

    /// Live Build on an agent chat, while voice mode is offered (`UnfinishedFeature.voice`: never in Release).
    func liveBuildItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard liveBuild != nil, AgentVoiceLauncher.shared.isAvailable else { return [] }
        return [TabsKitMenuItem(id: Self.liveBuildItemID, title: LiveBuildText.title, systemImage: "waveform.badge.mic") { [weak self] in
            self?.startLiveBuild(tab.id)
        }]
    }

    func startLiveBuild(_ id: String) {
        dismissKeyboard()
        liveBuild?.open(self, tabID: id)
    }
}
#endif
