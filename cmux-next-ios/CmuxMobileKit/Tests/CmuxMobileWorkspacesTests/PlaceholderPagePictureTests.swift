#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-03: "I never want to see it or anything that looks similar to it". A terminal tab
/// with no terminal (`PlaceholderTerminalTabContent`) draws no card in the middle of its page: the
/// page is the terminal's black, and one dim line by the composer says why, with Retry. Its pictures
/// (iPhone 17 Pro page, light and dark app appearance; a terminal page is dark in both) are recorded.
@MainActor @Suite struct PlaceholderPagePictureTests {
    /// An iPhone 17 Pro's screen, in points.
    static let page = CGSize(width: 402, height: 874)
    static let insets = EdgeInsets(top: 62, leading: 0, bottom: 98, trailing: 0)

    static func picture(dark: Bool, retry: Bool) throws -> UIImage {
        let tab = WorkspaceTab(id: "s7", kind: .terminal, title: "zsh")
        // Set in an if: Xcode 27.2 reads `retry ? {} : nil` as a non-Sendable closure and refuses it.
        var action: (@MainActor () async -> Void)?
        if retry { action = {} }
        let view = PlaceholderTerminalPage(tab: tab, insets: insets, retry: action)
            .frame(width: page.width, height: page.height)
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3
        return try #require(renderer.uiImage, "the page did not render")
    }

    /// The share of the page's middle half (between its top bar and its composer, where a card
    /// sat) drawn in anything but the terminal's black.
    static func middleInk(_ image: UIImage) throws -> Double {
        let cg = try #require(image.cgImage)
        let width = cg.width, height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        try #require(drawn)
        var inked = 0, counted = 0
        for y in (height / 4)..<(height * 3 / 4) {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let luma = 0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2])
                if luma > 24 { inked += 1 }
                counted += 1
            }
        }
        return Double(inked) / Double(max(counted, 1))
    }

    @Test(arguments: [false, true]) func thePageHasNoCardInItsMiddle(dark: Bool) throws {
        for retry in [false, true] {
            let image = try Self.picture(dark: dark, retry: retry)
            let name = "placeholder-page-\(dark ? "dark" : "light")\(retry ? "-retry" : "")"
            if let png = image.pngData() { Attachment.record(png, named: name + ".png") }
            let ink = try Self.middleInk(image)
            #expect(ink < 0.001, "\(name): \(Int(ink * 1000) / 10)% of the page's middle is drawn: a card is back")
        }
    }
}
#endif
