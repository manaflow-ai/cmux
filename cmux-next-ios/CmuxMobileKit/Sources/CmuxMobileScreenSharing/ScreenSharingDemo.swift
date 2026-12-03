// DEBUG builds only: no demo plumbing ships in Release or Production.
#if DEBUG && os(iOS)
import CmuxScreenKit
import CmuxScreenKitUI
public import SwiftUI

/// `-CmuxMobileScreenSharingDemo`: the Screen Sharing viewer, with the same
/// chrome the real viewer shows, on the built-in demo desktop (a loopback
/// screen server in this app), so the viewer's controls can be tried and
/// UI-tested without a Mac. `-CmuxMobileScreenSharingDemoSource locked|asleep`
/// shows the Mac-is-locked / display-asleep notice.
public struct ScreenSharingDemoRoot: View {
    @State private var session = ScreenSession(demoPreferences: ScreenPreferences())

    public init() {}

    public static var isRequested: Bool { CommandLine.arguments.contains("-CmuxMobileScreenSharingDemo") }

    private static func argument(after flag: String) -> String? {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    private static var sourceState: ScreenSourceState? {
        argument(after: "-CmuxMobileScreenSharingDemoSource").flatMap(ScreenSourceState.init(rawValue:))
    }

    public var body: some View {
        // The shared CmuxScreenKit no longer takes a notice placement: the
        // notice shows where the kit puts it.
        ScreenSessionView(session: session, features: ScreenSharingViewerScreen.features) {}
            .onAppear {
                // Turns with the phone like the real viewer.
                ScreenSharingOrientation.shared.begin()
                session.connect()
                if let state = Self.sourceState { session.receiveSourceState(state) }
            }
            .onDisappear { ScreenSharingOrientation.shared.end() }
    }
}
#endif
