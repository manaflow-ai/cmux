#if DEBUG
import SwiftUI

/// `-cmux-hold-external-opens`: a link the app would hand to Safari (or another app) is held and
/// shown in a probe instead. The App Review gate's dead-control walk judges a link by what its tap
/// changed; handing off launched Safari, and Safari crashes on the slim simulators the gate runs on,
/// so `testSettingsHaveNoDeadControls` failed on every PR (#67616, #63553, #38805) for a reason in
/// no app code. Held, the tap still changes the tree (this probe appears), so a live link is judged
/// live, and a link that opens nothing still reads dead.
@MainActor
@Observable
final class ExternalOpenHold {
    static let isRequested = ProcessInfo.processInfo.arguments.contains("-cmux-hold-external-opens")
    static let shared = ExternalOpenHold()

    private(set) var opened: [String] = []

    var action: OpenURLAction {
        OpenURLAction { url in
            // SwiftUI runs an OpenURLAction on the main thread.
            MainActor.assumeIsolated { self.opened.append(url.absoluteString) }
            return .handled
        }
    }
}

/// The held opens, newest last, for the walk's signature (`debug.external-opens`).
struct ExternalOpenHoldProbe: View {
    var body: some View {
        let hold = ExternalOpenHold.shared
        if ExternalOpenHold.isRequested, !hold.opened.isEmpty {
            let text = hold.opened.joined(separator: " ")
            Text(text)
                .lineLimit(1)
                .frame(width: 4, height: 4)
                .clipped()
                .opacity(0.02)
                .allowsHitTesting(false)
                .accessibilityIdentifier("debug.external-opens")
                .accessibilityLabel(text)
        }
    }
}

extension View {
    /// Installs the hold when requested; otherwise the system's `openURL` stays.
    @ViewBuilder
    func holdingExternalOpens() -> some View {
        if ExternalOpenHold.isRequested {
            environment(\.openURL, ExternalOpenHold.shared.action)
        } else {
            self
        }
    }
}
#endif
