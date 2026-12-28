@testable import CmuxNextBrowser
import Foundation
import Testing

nonisolated struct TerminalLinkResolverFastPathTests {
    @Test func relativeFileUnderCWDResolvesWithoutGitRootAndFallsBackToGitRoot() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tlr-fast-\(UUID().uuidString)", isDirectory: true)
        let nested = root.appendingPathComponent("packages/sub", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try Data().write(to: root.appendingPathComponent(".git"))
        let rootFile = root.appendingPathComponent("README.md")
        let nestedFile = nested.appendingPathComponent("local.swift")
        try Data("root".utf8).write(to: rootFile)
        try Data("local".utf8).write(to: nestedFile)

        let resolver = TerminalLinkResolver()
        // Direct hit under cwd
        #expect(resolver.resolve("local.swift:12:4", cwd: nested.path, fileManager: fm) == .file(nestedFile.standardizedFileURL, isDirectory: false))
        // Fallback to git root above cwd
        #expect(resolver.resolve("README.md", cwd: nested.path, fileManager: fm) == .file(rootFile.standardizedFileURL, isDirectory: false))
    }

    @Test func webURLSkipsLocalHostAndFileSystem() throws {
        let resolver = TerminalLinkResolver()
        let expected = try #require(URL(string: "https://example.com/docs"))
        #expect(resolver.resolve("https://example.com/docs", cwd: "/tmp") == .url(expected))
    }
}
