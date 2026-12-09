import Foundation
import Testing
@testable import CmuxUpdaterCore

@Suite struct SparkleInstallationStagingTests {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sparkle-staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeApp(_ url: URL, plist: Bool, modified: Date) throws {
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: contents.appendingPathComponent("stub"))
        if plist { try Data("<plist/>".utf8).write(to: contents.appendingPathComponent("Info.plist")) }
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    @Test func removesOlderUnsignedCopiesKeepsNewerAndSigned() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date()
        let old = now.addingTimeInterval(-3600)
        let current = root.appendingPathComponent("Current.app")
        try makeApp(current, plist: true, modified: now.addingTimeInterval(-60))
        let installation = root.appendingPathComponent("Installation")
        let staleNoPlist = installation.appendingPathComponent("a/cmux NIGHTLY.app")
        let staleSigned = installation.appendingPathComponent("b/cmux NIGHTLY.app")
        let inFlight = installation.appendingPathComponent("c/cmux NIGHTLY.app")
        try makeApp(staleNoPlist, plist: false, modified: old)
        try makeApp(staleSigned, plist: true, modified: old)
        try makeApp(inFlight, plist: false, modified: now)

        let sweeper = SparkleInstallationStaging { SparkleInstallationStaging.hasInfoPlist($0) }
        sweeper.removeStale(installationURL: installation, currentInstallURL: current)

        #expect(!FileManager.default.fileExists(atPath: staleNoPlist.path))
        #expect(!FileManager.default.fileExists(atPath: installation.appendingPathComponent("a").path))
        #expect(FileManager.default.fileExists(atPath: staleSigned.path))
        #expect(FileManager.default.fileExists(atPath: inFlight.path))
    }

    @Test func missingInstallationDirectoryIsNoOp() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let removed = SparkleInstallationStaging().removeStale(
            installationURL: root.appendingPathComponent("none"), currentInstallURL: root)
        #expect(removed.isEmpty)
    }
}
