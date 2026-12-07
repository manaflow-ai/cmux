@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextRemoteLocalhostService
import CmuxNextWakeups

/// The cache as tests made it before it took the app's sidebar row changes (`rows:`): a test's cache gets row
/// changes nobody hears. The app has no such init, so it cannot make a cache without its own.
extension TabContentCache {
    convenience init(daemon: DaemonService, cef: CEFEngine = CEFEngine(stores: .inMemory(), signInCallbacks: CEFSignInCallbacks()),
                     fileInput: any WebFileInputAnswering, afterFrame: @escaping (@escaping @MainActor () -> Void) -> Void = { AfterFrameCommit().run($0) },
                     resizes: ResizeCoordinator = ResizeCoordinator(), memoryPressure: MemoryPressureEvents? = nil, localhost: RemoteLocalhostService? = nil) {
        self.init(daemon: daemon, cef: cef, fileInput: fileInput, afterFrame: afterFrame, resizes: resizes, memoryPressure: memoryPressure,
                  localhost: localhost, rows: WorkspaceRowChanges())
    }
}
