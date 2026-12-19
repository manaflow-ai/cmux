import Foundation
@testable import CmuxMobileShell

#if os(iOS)
extension ShellModel {
    /// Waits until this shell's moves (`navigate`) have run, at most 20 s (a busy main thread under CI load can take seconds; settled, it returns at once).
    ///
    /// `navigate` runs a move's steps at once only while no tracked stack is in a window anywhere
    /// in the process (`NavigationTransitions.shared`), else on the next frames. Swift Testing
    /// runs suites side by side, and some put a whole shell on screen (WorkspaceOverPageTests,
    /// ShellAttachesLiveOnColdLaunchTests, WorkspacesSplitTests). While one is up, a check made in
    /// the same turn as a link read the screen before the move: FeedDevOnlyTests saw Settings, not
    /// the Feed (ios-live run 20261205T160401Z-28499); WorkspaceOverPageTests saw the page before
    /// the link (20261205T161951Z-30932). With nothing on screen it returns at once.
    func navigationSettled() async {
        let deadline = ContinuousClock.now + .seconds(20)
        while navigator.running || !navigator.queue.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
#endif
