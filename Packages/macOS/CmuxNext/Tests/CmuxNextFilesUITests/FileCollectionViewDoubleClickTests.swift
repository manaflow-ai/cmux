import AppKit
@testable import CmuxNextFilesUI
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct FileCollectionViewDoubleClickTests {
    private final class SingleItemDataSource: NSObject, NSCollectionViewDataSource {
        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { 1 }
        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = NSCollectionViewItem()
            item.view = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 80))
            return item
        }
    }

    private static func doubleClickEvent(at point: CGPoint, in window: NSWindow,
                                         modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 2, pressure: 1))
    }

    @Test func modifiedDoubleClicksDoNotOpenFile() throws {
        _ = NSApplication.shared
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 80, height: 80)
        let collection = FileCollectionView(frame: NSRect(x: 0, y: 0, width: 240, height: 160))
        collection.collectionViewLayout = layout
        let dataSource = SingleItemDataSource()
        collection.dataSource = dataSource
        let window = NSWindow(contentRect: collection.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = collection
        collection.reloadData()
        collection.layoutSubtreeIfNeeded()

        var opened: [Int] = []
        collection.doubleClick = { opened.append($0) }

        let pt = collection.convert(CGPoint(x: 40, y: 40), to: nil)
        #expect(collection.indexPathForItem(at: collection.convert(pt, from: nil)) != nil)

        for mod: NSEvent.ModifierFlags in [[.command], [.option], [.control], [.shift]] {
            collection.mouseDown(with: try Self.doubleClickEvent(at: pt, in: window, modifiers: mod))
        }
        #expect(opened.isEmpty, "modified double-clicks must not open the item")

        collection.mouseDown(with: try Self.doubleClickEvent(at: pt, in: window))
        #expect(opened == [0])
    }
}
