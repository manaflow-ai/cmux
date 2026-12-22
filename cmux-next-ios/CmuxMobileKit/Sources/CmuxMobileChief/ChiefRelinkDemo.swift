#if DEBUG && canImport(UIKit)
import CmuxConversationCore
import Foundation
import UIKit

/// The demo scene's Chief whose link to its Mac comes back after the app was away
/// (`-cmux-mobile-demo chief-relink`, ChiefReturnKeepsPlaceUITests).
extension ChiefSession {
    /// Puts this Chief on Mac `mac` over the mock Chief, as a live link does. Each time the app comes
    /// back to the foreground the link is new, as after a minute or more in the background (the
    /// system suspended the app and its socket died): the Chief goes offline on that Mac at once
    /// (``ChiefOfflineBackend`` waiting for the link), and `relinkAfter` later the new link's
    /// backend replaces it, the swaps the link's coordinator makes (`LiveCoordinator.startChief`).
    public func showDemoRelinkOnReturn(mac: String, relinkAfter: Duration = .seconds(2)) {
        macID = mac
        use(ChiefMockBackend())
        status = nil
        relinkDemoObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.use(ChiefOfflineBackend(waitsForLink: true))
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: relinkAfter)
                    self?.use(ChiefMockBackend())
                }
            }
        }
    }
}
#endif
