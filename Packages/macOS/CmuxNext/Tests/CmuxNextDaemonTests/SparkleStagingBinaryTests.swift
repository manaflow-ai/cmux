import Foundation
import Testing

@testable import CmuxNextDaemon

@Suite("Daemon binary from an updater staging copy")
struct SparkleStagingBinaryTests {
    @Test func stagingFolderIsRecognised() {
        let staged = "/Users/x/Library/Caches/com.cmuxterm.app.nightly/org.sparkle-project.Sparkle/Installation/a/b/cmux NIGHTLY.app/Contents/Resources/bin/cmux-tui"
        #expect(DaemonLauncher.isUpdaterStagingPath(staged))
        #expect(!DaemonLauncher.isUpdaterStagingPath("/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux-tui"))
        #expect(!DaemonLauncher.isUpdaterStagingPath("/Users/x/org.sparkle-project.Sparkle-notes/cmux-tui"))
    }
}
