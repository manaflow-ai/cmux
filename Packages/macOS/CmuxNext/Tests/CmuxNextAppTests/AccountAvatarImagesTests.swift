import AppKit
@testable import CmuxNextAccounts
@testable import CmuxNextApp
import CmuxNextSidebar
import Testing

/// Leo 2026-10-20 (sidebar-footer.png): the signed-in account's footer avatar showed the "L" initial
/// instead of the profile picture. Stack Auth stores an uploaded picture as a `data:image/...;base64,`
/// URL, which the HTTPS-only loader dropped; the picture now decodes in place and draws in the circle.
@MainActor struct AccountAvatarImagesTests {
    private static func png(pixels: Int = 4) throws -> Data {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @Test func anInlinePictureDecodesToItsBytes() throws {
        let png = try Self.png()
        let url = "data:image/png;base64,\(png.base64EncodedString())"
        let payload = try #require(AccountAvatarImages.inlineURL(url))
        #expect(AccountAvatarImages.decodeInline(payload) == png)
    }

    @Test func otherURLsAreNotInline() {
        #expect(AccountAvatarImages.inlineURL("https://avatars.githubusercontent.com/u/1") == nil)
        #expect(AccountAvatarImages.inlineURL("data:text/plain;base64,aGk=") == nil, "not an image")
        #expect(AccountAvatarImages.inlineURL("data:image/svg+xml,<svg/>") == nil, "not base64")
    }

    @Test func anInlinePayloadThatIsNoPictureDecodesToNothing() throws {
        let payload = try #require(AccountAvatarImages.inlineURL("data:image/png;base64,\(Data("not a png".utf8).base64EncodedString())"))
        #expect(AccountAvatarImages.decodeInline(payload) == nil)
    }

    /// The large picture takes long to decode, as a busy Mac takes long for the small one.
    @Test(arguments: [4, 4096]) func theSignedInAccountDrawsItsLoadedPicture(pixels: Int) async throws {
        let png = try Self.png(pixels: pixels)
        let url = "data:image/png;base64,\(png.base64EncodedString())"
        let images = AccountAvatarImages()
        images.load(url)
        let deadline = ContinuousClock.now + .seconds(30)
        while images.data[url] == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let bytes = try #require(images.data[url], "the inline picture loads")
        let dataURL = try #require(images.dataURL(for: url), "the web data URL is populated alongside the raw bytes")
        #expect(dataURL.hasPrefix("data:image/png;base64,"))
        let account = try #require(SidebarAccount(name: nil, email: "leo@cmux.com", imageData: bytes))
        #expect(account.avatar.imageData == png, "the footer avatar draws the picture, not the initial")
        #expect(account.avatar.initial == "L", "the initial stays the fallback")
    }

    @Test func webDataURLDownscalesLargeAvatarsToCompactPNG() throws {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let largePNG = try #require(rep.representation(using: .png, properties: [:]))
        let encoded = try #require(AccountAvatarImages.webDataURL(from: largePNG))
        #expect(encoded.hasPrefix("data:image/png;base64,"))
        let payload = try #require(AccountAvatarImages.inlineURL(encoded))
        let thumbBytes = try #require(AccountAvatarImages.decodeInline(payload))
        let thumbRep = try #require(NSBitmapImageRep(data: thumbBytes))
        #expect(thumbRep.pixelsWide <= 128)
        #expect(thumbRep.pixelsHigh <= 128)
    }
}
