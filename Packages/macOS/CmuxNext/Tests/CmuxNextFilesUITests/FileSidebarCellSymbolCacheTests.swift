import AppKit
@testable import CmuxNextFilesUI
import Testing

@MainActor
@Suite struct FileSidebarCellSymbolCacheTests {
    @Test func reusesCachedSymbolsAndNeverCachesNilMisses() {
        _ = NSApplication.shared
        let cell = FileSidebarCell()
        var resolved: [String] = []
        var allowImage = false
        cell.resolveSymbol = { name in
            resolved.append(name)
            return allowImage ? NSImage(size: NSSize(width: 14, height: 14)) : nil
        }

        let missingURL = URL(fileURLWithPath: "/tmp/missing")
        cell.show(.favorite(missingURL, name: "Missing", symbol: "missing.sym"), eject: { _ in })
        cell.show(.favorite(missingURL, name: "Missing", symbol: "missing.sym"), eject: { _ in })
        #expect(resolved == ["missing.sym", "missing.sym"])

        allowImage = true
        let homeURL = URL(fileURLWithPath: "/tmp/home")
        let docsURL = URL(fileURLWithPath: "/tmp/docs")
        cell.show(.favorite(homeURL, name: "Home", symbol: "house"), eject: { _ in })
        let firstHouse = cell.imageView?.image
        cell.show(.favorite(docsURL, name: "Docs", symbol: "doc"), eject: { _ in })
        cell.show(.favorite(homeURL, name: "Home", symbol: "house"), eject: { _ in })
        let secondHouse = cell.imageView?.image

        #expect(resolved == ["missing.sym", "missing.sym", "house", "doc"])
        #expect(firstHouse != nil)
        #expect(firstHouse.map(ObjectIdentifier.init) == secondHouse.map(ObjectIdentifier.init))
    }
}
