#if DEBUG
import CmuxMobileModel
import SwiftUI

/// The app root's half of `-cmux-hold-external-opens` (CmuxMobileModel's ExternalOpenHold): a
/// link SwiftUI would open is held, and the held opens show in `debug.external-opens` for the UI
/// tests. Held, a tap still changes the tree (this probe appears), so a live link is judged live,
/// and a link that opens nothing still reads dead.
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
            environment(\.openURL, OpenURLAction { url in
                // SwiftUI runs an OpenURLAction on the main thread.
                MainActor.assumeIsolated { _ = ExternalOpenHold.shared.hold(url) }
                return .handled
            })
        } else {
            self
        }
    }
}
#endif
