import AppKit
@testable import CmuxNextActions
import Foundation
import Testing

/// The picture a person gave their own action (cmux.json `actions.<name>.icon`) is read ahead of the menu, which
/// draws it at a row's icon size with its shape and colors kept.
@MainActor
struct ActionMenuPicturesTests {
    @Test func aPictureIsReadAheadOfTheMenuAndFitsARow() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "cn-menu-picture-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 32, bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                   bytesPerRow: 0, bitsPerPixel: 0))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
        let registry = ActionRegistry(catalog: [])
        func load(_ id: ActionID) -> Task<Void, Never>? {
            var action = Action(id: id, title: "Run Tests", handler: {})
            action.menuIcon = .image(file)
            registry.register(action)
            return OwnActionRow.loadPicture(of: action, in: registry)
        }
        #expect(load("cmuxProject.run-tests") == nil, "a repository's action is no row, so its file is not read")
        let read = load("cmuxConfig.run-tests")
        #expect(OwnActionRow.icon(for: "cmuxConfig.run-tests", in: registry) == nil, "a menu does not wait for the file")
        await read?.value
        let picture = try #require(OwnActionRow.icon(for: "cmuxConfig.run-tests", in: registry))
        #expect(picture.size == NSSize(width: 16, height: 8))
        #expect(!picture.isTemplate)

        try FileManager.default.removeItem(at: file)
        await load("cmuxConfig.run-tests")?.value
        #expect(OwnActionRow.icon(for: "cmuxConfig.run-tests", in: registry) == nil, "the file is gone")
    }
}
