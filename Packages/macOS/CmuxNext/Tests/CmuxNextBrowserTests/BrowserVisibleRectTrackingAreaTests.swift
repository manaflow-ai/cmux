import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

@MainActor
struct BrowserVisibleRectTrackingAreaTests {
    @Test func browserViewsKeepTheirVisibleRectTrackingAreasAcrossUpdates() throws {
        _ = NSApplication.shared
        let url = try #require(URL(string: "https://example.com"))
        let suggestion = BrowserSuggestion(kind: .history, title: "Example", detail: "example.com", url: url, score: 1)
        let extensionInfo = BrowserExtensionInfo(id: "ext-1", name: "Test Extension")
        let extensionItem = ExtensionsMenuItemView(
            info: extensionInfo,
            icon: nil,
            access: .thisSite,
            canPin: true,
            hasSidePanel: false
        )
        let views: [NSView] = [
            ChromiumHostPageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)),
            CEFDevToolsDivider(frame: NSRect(x: 0, y: 0, width: 6, height: 300)),
            SuggestionRowView(suggestion: suggestion),
            PageInfoIconButton(symbol: "xmark", label: "Close", handler: {}),
            extensionItem,
            extensionItem.primary,
        ]
        for view in views {
            view.frame = NSRect(x: 0, y: 0, width: 200, height: 32)
            let foreignOwner = NSObject()
            let foreign = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: foreignOwner)
            view.addTrackingArea(foreign)

            view.updateTrackingAreas()
            let initial = view.trackingAreas.filter { $0.owner === view }
            let area = try #require(initial.first, "\(type(of: view)) registered no owned tracking area")
            #expect(initial.count == 1, "\(type(of: view)) registered \(initial.count) owned tracking areas")
            #expect(area.options.contains(.inVisibleRect), "\(type(of: view)) tracking area missing .inVisibleRect")

            for step in 1...5 {
                view.frame = NSRect(x: 0, y: 0, width: 200 + CGFloat(step * 4), height: 32)
                view.updateTrackingAreas()
            }
            let after = view.trackingAreas.filter { $0.owner === view }
            #expect(after.count == 1 && after.first === area, "\(type(of: view)) churned its .inVisibleRect tracking area across updates")
            #expect(view.trackingAreas.contains { $0 === foreign }, "\(type(of: view)) removed a foreign tracking area")

            view.removeTrackingArea(area)
            view.updateTrackingAreas()
            let recreated = view.trackingAreas.filter { $0.owner === view }
            #expect(recreated.count == 1 && recreated.first !== area, "\(type(of: view)) failed to recover after external removal")
        }
    }
}
