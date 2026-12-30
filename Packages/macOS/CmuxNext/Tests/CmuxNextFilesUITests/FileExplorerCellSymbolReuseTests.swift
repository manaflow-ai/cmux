import AppKit
@testable import CmuxNextFilesUI
import Foundation
import Testing

@MainActor
struct FileExplorerCellSymbolReuseTests {
    @Test func explorerCellsShareCachedFolderAndDocumentSymbols() throws {
        let cellA = FileExplorerCell(identifier: NSUserInterfaceItemIdentifier("a"))
        let cellB = FileExplorerCell(identifier: NSUserInterfaceItemIdentifier("b"))
        let folderRow = FileExplorerRow(url: URL(fileURLWithPath: "/tmp/src"), name: "src", depth: 0, isFolder: true, isExpanded: true)
        let fileRow = FileExplorerRow(url: URL(fileURLWithPath: "/tmp/a.swift"), name: "a.swift", depth: 1, isFolder: false, isExpanded: false)

        cellA.show(folderRow)
        cellB.show(folderRow)
        let folderIconA = try #require(cellA.imageView?.image)
        let folderIconB = try #require(cellB.imageView?.image)
        #expect(folderIconA === folderIconB)

        cellA.show(fileRow)
        cellB.show(fileRow)
        let docIconA = try #require(cellA.imageView?.image)
        let docIconB = try #require(cellB.imageView?.image)
        #expect(docIconA === docIconB)
        #expect(docIconA !== folderIconA)
    }
}
