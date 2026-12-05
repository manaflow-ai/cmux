@testable import CmuxNextCloud
import Foundation
import Testing

/// A compose's prep copy is taken by its Send only when nothing under the folder changed after the copy began.
@Suite struct CloudFolderChangesTests {
    private func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("folder-changes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: url.appendingPathComponent("README.md"))
        return url.path
    }

    @Test func aFileWrittenAfterTheReadingIsAChange() async throws {
        let root = try folder()
        let since = CloudFolderChanges.now()
        try Data("b".utf8).write(to: URL(fileURLWithPath: root).appendingPathComponent("README.md"))
        #expect(await CloudFolderChanges.changed(root, since: since, grace: .milliseconds(500), limit: .seconds(5)))
    }

    @Test func aFileWrittenBeforeTheReadingIsNot() async throws {
        let root = try folder()
        try await Task.sleep(for: .milliseconds(500))
        let since = CloudFolderChanges.now()
        #expect(await !CloudFolderChanges.changed(root, since: since, grace: .milliseconds(300), limit: .seconds(5)))
    }

    @Test func aTemporaryFolderOnTheStartupVolumeKeepsHistory() throws {
        #expect(CloudFolderChanges.historyKept(try folder()))
        #expect(!CloudFolderChanges.historyKept("/no/such/folder-\(UUID().uuidString)"))
    }

    @Test func gitAndFinderFilesDoNotCount() {
        #expect(!CloudFolderChanges.counts("/r/app/.git/index", folder: "/r/app"))
        #expect(!CloudFolderChanges.counts("/r/app/src/.DS_Store", folder: "/r/app/"))
        #expect(CloudFolderChanges.counts("/r/app/src/main.swift", folder: "/r/app"))
        #expect(CloudFolderChanges.counts("/r/app/.gitignore", folder: "/r/app"))
    }
}
