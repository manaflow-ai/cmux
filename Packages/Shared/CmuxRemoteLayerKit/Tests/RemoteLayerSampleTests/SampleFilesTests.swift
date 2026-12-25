import Foundation
@testable import RemoteLayerSample
import Testing

/// The sample keeps one file per tab, named by the tab's id, and deletes the one whose link it is told is gone.
@Suite struct SampleFilesTests {
    @Test func eachTabHasItsOwnFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sample-files-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = SampleFiles(folder: folder)
        #expect(files.links.isEmpty && files.load("tab_1") == nil)
        let one = SampleState(link: try #require(URL(string: "cmux://tab/tab_1")), presses: 3, checked: true, level: 0.2, text: "a")
        // The same id in another cmux's scheme is another link: only its own file may go.
        let two = SampleState(link: try #require(URL(string: "cmux-nightly://tab/tab_2")))
        try files.save(one, for: "tab_1")
        try files.save(two, for: "tab_2")
        #expect(files.load("tab_1") == one && files.load("tab_2") == two)
        #expect(Set(files.links) == [one.link, two.link])
        try #require(FileManager.default.fileExists(atPath: folder.appending(path: "tab_1.json").path))
        files.delete(try #require(URL(string: "cmux://tab/tab_2")))
        #expect(files.links.count == 2)
        files.delete(one.link)
        #expect(files.load("tab_1") == nil && files.load("tab_2") == two)
    }
}
