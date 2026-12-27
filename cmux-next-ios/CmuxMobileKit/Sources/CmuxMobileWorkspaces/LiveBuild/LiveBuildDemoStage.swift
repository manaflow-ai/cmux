#if os(iOS) && DEBUG
public import SwiftUI

/// Live Build alone on screen, for screenshots and recordings on a scripted workspace
/// (`LiveBuildDemoRoot`): the same model and screen the workspace presents.
public struct LiveBuildDemoStage: View {
    @State private var host: LiveBuildHost
    private let source: WorkspaceTabsSource
    private let tabID: String

    public init(source: WorkspaceTabsSource, tabID: String, voice: LiveBuildVoice) {
        _host = State(initialValue: LiveBuildHost(voice: voice))
        self.source = source
        self.tabID = tabID
    }

    public var body: some View {
        ZStack {
            if let model = host.model { LiveBuildScreen(model: model, voice: host.voice, close: {}) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { host.open(source, tabID: tabID) }
    }
}
#endif
