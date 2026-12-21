#if os(iOS) && DEBUG
public import SwiftUI

/// Live Build alone on screen, for screenshots and recordings on a scripted workspace
/// (`LiveBuildDemoRoot`): the same model and screen the workspace presents.
public struct LiveBuildDemoStage: View {
    @State private var model: LiveBuildModel?
    private let voice: LiveBuildVoice

    public init(source: WorkspaceTabsSource, tabID: String, voice: LiveBuildVoice) {
        _model = State(initialValue: LiveBuildModel(source: source, tabID: tabID))
        self.voice = voice
    }

    public var body: some View {
        if let model { LiveBuildScreen(model: model, voice: voice, close: {}) }
    }
}
#endif
