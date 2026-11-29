import AppKit
@testable import CmuxNextSidebar
import Testing

/// The split miniature's four styles (Leo 2026-11-27, ask-41ab071a20: "this hover preview is a bit shit"), each as the
/// hover card draws it over the gallery's made-up page, shell and chat (``WorkspaceHoverCardGallery/paneShapeCards``).
/// With `PANE_SHAPE_GALLERY_OUT` set, each card is written there as a PNG, light and dark, for the PR's pictures.
@MainActor @Suite(.serialized) struct WorkspacePaneShapeGalleryTests {
    @Test func everyStyleDrawsAtItsHeight() throws {
        let cards = WorkspaceHoverCardGallery.paneShapeCards(now: Date())
        #expect(cards.count == WorkspacePaneShapeView.Style.variants.count)
        // A relative path is from the repository's root (`cmux-ci run --artifact` reads it there).
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let out = ProcessInfo.processInfo.environment["PANE_SHAPE_GALLERY_OUT"].map { URL(fileURLWithPath: $0, relativeTo: root) }
        if let out { try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
        for (index, (name, view)) in cards.enumerated() {
            for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                view.appearance = NSAppearance(named: appearance)
                view.setFrameSize(view.fittingSize)
                view.layoutSubtreeIfNeeded()
                #expect(view.bounds.height > WorkspacePaneShapeView.Style.variants[index].height, "\(name)")
                guard let out, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                let file = out.appending(path: "\(index)-\(mode).png")
                try #require(rep.representation(using: .png, properties: [:])).write(to: file)
            }
        }
    }
}
