#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// The app's root: the engine client (threads, turns, approvals, diffs and terminals of the
/// cmux engine on a paired computer), with a Mac entry that opens the cmux mobile link
/// features (terminals, browser, screen sharing, voice) under their own sign-in.
///
/// The engine pairs over the LAN or a tailnet with a pairing link or code; the Mac entry keeps
/// the cmux account and mobile link. The two never share credentials.
///
/// The Mac entry is built once and stays mounted behind the engine, hidden until the person
/// opens it: its sign-in restore, Mac link, notification and link routing and (DEBUG) the
/// hand-off's readiness receipt run from launch, as they did when it was the app's root, and
/// opening it shows that same instance instead of building a second one. While hidden it holds
/// its own root sheets, alerts and call screen (`cmuxMobileRootIsFront`), so they never show over
/// the engine; a call brings it to front (`cmuxMobileBringRootToFront`).
@MainActor
public struct CmuxEngineHome<MacEntry: View>: View {
    @State private var model: FeatureRootModel
    @State private var showsMac = false
    private let macEntry: () -> MacEntry

    public init(@ViewBuilder macEntry: @escaping () -> MacEntry) {
        // One client per process: a View's init runs again on each parent update.
        _model = State(initialValue: Self.sharedModel())
        self.macEntry = macEntry
    }

    public var body: some View {
        ZStack {
            macEntry()
                .environment(\.cmuxMobileRootIsFront, showsMac)
                .environment(\.cmuxMobileBringRootToFront, CmuxMobileBringRootToFront { showsMac = true })
                .overlay(alignment: .topTrailing) {
                    if showsMac {
                        Button("Close", systemImage: "xmark") { showsMac = false }
                            .labelStyle(.iconOnly)
                            .padding(12)
                            .accessibilityIdentifier("engine-close-mac")
                    }
                }
                .opacity(showsMac ? 1 : 0)
                .allowsHitTesting(showsMac)
                .accessibilityHidden(!showsMac)
            RootView {
                PlatformRootView(model: model)
            }
            .opacity(showsMac ? 0 : 1)
            .allowsHitTesting(!showsMac)
            .accessibilityHidden(showsMac)
        }
        .environment(\.cmuxEngineMacEntry, CmuxEngineMacEntry { showsMac = true })
        // A cmux link (`cmux://…`, a Mac build's scheme) or a cmux.com universal link is the Mac
        // entry's: it handles it itself, and the home shows it. Engine links stay on the engine.
        .onOpenURL { url in
            if Self.isMacEntryLink(url) { showsMac = true }
        }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { _ in showsMac = true }
    }

    static func isMacEntryLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "cmux" || scheme.hasPrefix("cmux-nightly") || scheme.hasPrefix("cmux-rc")
            || (scheme.hasPrefix("cmux-dev") && !scheme.hasPrefix("cmux-engine"))
    }
}

@MainActor private var engineRootModel: FeatureRootModel?

extension CmuxEngineHome {
    fileprivate static func sharedModel() -> FeatureRootModel {
        if let engineRootModel { return engineRootModel }
        #if DEBUG
        EngineDebugFixture.installIfRequested(catalogURL: EnvironmentStore().fileURL)
        #endif
        let made = FeatureRootModel(client: NativeFeatureClient())
        engineRootModel = made
        return made
    }
}

/// Brings the mounted cmux mobile link app (the Mac entry) to the front.
struct CmuxEngineMacEntry {
    let open: @MainActor () -> Void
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

    var body: some View {
        if let macEntry {
            Button {
                macEntry.open()
            } label: {
                Label("Open your Mac", systemImage: "desktopcomputer")
            }
            .accessibilityIdentifier("engine-open-mac")
        }
    }
}
#endif
