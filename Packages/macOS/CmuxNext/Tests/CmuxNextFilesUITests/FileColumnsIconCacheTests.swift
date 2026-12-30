import AppKit
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct FileColumnsIconCacheTests {
    private struct EmptyLister: DirectoryListing {
        func list(_ folder: URL) async throws -> [FileEntry] { [] }
        func entry(at url: URL) async -> FileEntry? { nil }
    }

    private func makeColumns(icons: FileIconProvider) -> FileColumnsView {
        let actions = FilesPaneActions(
            activate: { _ in },
            select: { _, _ in },
            sort: { _ in },
            rename: { _, _ in },
            drop: { _, _, _, _ in },
            menu: { _ in NSMenu() },
            key: { _ in false },
            browse: { _ in }
        )
        return FileColumnsView(actions: actions, icons: icons, lister: EmptyLister())
    }

    @Test func sizedIconReusesSixteenPointCopyAndBoundsCacheSize() throws {
        let icons = FileIconProvider()
        let columns = makeColumns(icons: icons)

        let swiftFile = FileEntry(url: URL(fileURLWithPath: "/tmp/example.swift"), kind: .file)
        let rawIcon = icons.icon(for: swiftFile)
        let rawOriginalSize = rawIcon.size

        let first = try #require(columns.sizedIcon(for: swiftFile))
        let second = try #require(columns.sizedIcon(for: swiftFile))
        #expect(first === second)
        #expect(first.size == NSSize(width: 16, height: 16))
        #expect(first !== rawIcon)
        #expect(rawIcon.size == rawOriginalSize)

        // Two different files sharing the same provider icon reuse the same 16x16 copy.
        let otherSwiftFile = FileEntry(url: URL(fileURLWithPath: "/tmp/other.swift"), kind: .file)
        let third = try #require(columns.sizedIcon(for: otherSwiftFile))
        #expect(third === first)

        // Overflowing past 128 unique extensions keeps the cache strictly bounded.
        for index in 0..<140 {
            let entry = FileEntry(url: URL(fileURLWithPath: "/tmp/file.\(index)ext"), kind: .file)
            let sized = try #require(columns.sizedIcon(for: entry))
            #expect(sized.size == NSSize(width: 16, height: 16))
        }
        #expect(columns.sizedIcons.count <= 128)
    }
}
