import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

@MainActor
struct RemoteTerminalFolderInheritanceTests {
    @Test func foreignOsc7HostsNeverBecomeLocalFolders() {
        #expect(TabModel.path(reported: "file://remote.example/home/remote") == nil)
        #expect(TabModel.path(reported: "kitty-shell-cwd://remote.example/home/remote") == nil)
    }

    @Test func localOsc7HostsAndHostlessFileUrlsRemainUsable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-cwd-(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        let path = folder.path
        #expect(TabModel.path(reported: path) == path)
        #expect(TabModel.path(reported: folder.absoluteString) == path)
        #expect(TabModel.path(reported: "file://localhost(path)") == path)
        #expect(TabModel.path(reported: "kitty-shell-cwd://(MacName().kernelHostName())(path)") == path)
    }

    @Test func aNewReportReplacesSnapshotCwdIncludingAnExplicitRemoteClear() {
        let tab = TabModel(TabSnapshot(surface: 1, kind: .pty, cwd: "/stale/snapshot"))
        tab.setObservedCwd("/new/local/folder")
        #expect(tab.cwd == "/new/local/folder")
        tab.setObservedCwd(nil)
        #expect(tab.cwd == nil)
    }
}
