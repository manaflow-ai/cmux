#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Observation
public import SwiftUI

/// The open Live Build, owned above the workspace screens: iPhone Duo's fold swaps the split view
/// for the stack and builds the workspace's page again, and Live Build with its voice stays up.
@MainActor
@Observable
public final class LiveBuildHost {
    /// Live Build while it is open.
    private(set) var model: LiveBuildModel?
    /// Its screen is up, or still sliding away: the workspace under it draws none of the pages it
    /// may show (one web view or video layer is in one place at a time).
    private(set) var coversPages = false
    @ObservationIgnored let voice: LiveBuildVoice

    public init(voice: LiveBuildVoice) { self.voice = voice }

    /// Voice starts and ends here, with Live Build itself: never with a view, which a fold rebuilds.
    func open(_ source: WorkspaceTabsSource, tabID: String) {
        guard model == nil, let opened = LiveBuildModel(source: source, tabID: tabID) else { return }
        coversPages = true
        model = opened
        voice.start(opened.voiceSource)
    }

    func close() {
        guard model != nil else { return }
        model = nil
        voice.stop()
    }

    /// Its screen is gone: said by the cover and by the screen itself, so the workspace gets its
    /// pages back whichever of the two SwiftUI calls (after a fold, `onDismiss` alone was not enough).
    func left() {
        if model == nil { coversPages = false }
    }
}

/// Presents Live Build. Put it on the shell's root: a fold swaps what is inside a tab's page, and a
/// screen presented from there does not go when Live Build closes.
public struct LiveBuildCover: ViewModifier {
    let host: LiveBuildHost

    public init(host: LiveBuildHost) { self.host = host }

    public func body(content: Content) -> some View {
        content.fullScreenCover(item: Binding(get: { host.model }, set: { if $0 == nil { host.close() } }),
                                onDismiss: { host.left() }) { model in
            LiveBuildScreen(model: model, voice: host.voice, close: { host.close() })
                .onDisappear { host.left() }
                .cmuxMobileTint()
        }
    }
}
#endif
