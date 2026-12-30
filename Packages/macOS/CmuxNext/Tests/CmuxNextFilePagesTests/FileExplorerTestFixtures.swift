@testable import CmuxNextFilePages
import Foundation

enum FileExplorerTestFixtures {
    @MainActor final class Recorder: FileExplorerEffects {
        var viewable = true
        private(set) var openedInCmux: [URL] = []
        private(set) var openedInDefaultApp: [URL] = []
        private(set) var revealed: [URL] = []
        private(set) var copied: [String] = []
        private(set) var openedWith: [(URL, String)] = []
        private(set) var openedInCmuxAt: [FilePosition?] = []

        func openInCmux(_ file: URL, at position: FilePosition?) -> Bool {
            guard viewable else { return false }
            openedInCmux.append(file)
            openedInCmuxAt.append(position)
            return true
        }
        func openAsText(_ file: URL) -> Bool { true }
        func openInDefaultApp(_ item: URL) { openedInDefaultApp.append(item) }
        func revealInFinder(_ item: URL) { revealed.append(item) }
        func copy(_ text: String) { copied.append(text) }
        func open(_ item: URL, withApp app: String) async throws { openedWith.append((item, app)) }
    }

    static func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("file-explorer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        for path in ["Sources/App.swift", "README.md", ".hidden", "b.txt"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(path))
        }
        return root
    }
}
