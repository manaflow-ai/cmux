#if os(iOS)
import SwiftUI

/// The app's root: the engine client (threads, turns, approvals, diffs and terminals of the
/// cmux engine on a paired computer), with a Mac entry that opens the cmux mobile link
/// features (terminals, browser, screen sharing, voice) under their own sign-in.
///
/// The engine pairs over the LAN or a tailnet with a pairing link or code; the Mac entry keeps
/// the cmux account and mobile link. The two never share credentials.
@MainActor
public struct CmuxEngineHome<MacEntry: View>: View {
    @State private var model: FeatureRootModel
    private let macEntry: () -> MacEntry

    public init(@ViewBuilder macEntry: @escaping () -> MacEntry) {
        // One client per process: a View's init runs again on each parent update.
        _model = State(initialValue: Self.sharedModel())
        self.macEntry = macEntry
    }

    public var body: some View {
        RootView {
            PlatformRootView(model: model)
        }
        .environment(\.cmuxEngineMacEntry, CmuxEngineMacEntry { AnyView(macEntry()) })
    }
}

@MainActor private var engineRootModel: FeatureRootModel?

extension CmuxEngineHome {
    fileprivate static func sharedModel() -> FeatureRootModel {
        if let engineRootModel { return engineRootModel }
        let made = FeatureRootModel(client: NativeFeatureClient())
        engineRootModel = made
        return made
    }
}

/// The view the Mac tab (and the onboarding's Mac button) shows: the cmux mobile link app.
struct CmuxEngineMacEntry {
    let makeView: @MainActor () -> AnyView
}

private struct CmuxEngineMacEntryKey: EnvironmentKey {
    static let defaultValue: CmuxEngineMacEntry? = nil
}

extension EnvironmentValues {
    var cmuxEngineMacEntry: CmuxEngineMacEntry? {
        get { self[CmuxEngineMacEntryKey.self] }
        set { self[CmuxEngineMacEntryKey.self] = newValue }
    }
}

/// Before any computer is paired, the onboarding shows this button: the Mac features stay one
/// tap away for a person who only uses the cmux mobile link.
struct CmuxEngineMacEntryButton: View {
    @SwiftUI.Environment(\.cmuxEngineMacEntry) private var macEntry
    @State private var isPresented = false

    var body: some View {
        if let macEntry {
            Button {
                isPresented = true
            } label: {
                Label("Open your Mac", systemImage: "desktopcomputer")
            }
            .accessibilityIdentifier("engine-open-mac")
            .fullScreenCover(isPresented: $isPresented) {
                macEntry.makeView()
                    .overlay(alignment: .topTrailing) {
                        Button("Close", systemImage: "xmark") { isPresented = false }
                            .labelStyle(.iconOnly)
                            .padding(12)
                            .accessibilityIdentifier("engine-close-mac")
                    }
            }
        }
    }
}
#endif
