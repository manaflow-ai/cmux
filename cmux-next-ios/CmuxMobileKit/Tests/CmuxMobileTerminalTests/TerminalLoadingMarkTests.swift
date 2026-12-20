import Foundation
import Testing
@testable import CmuxMobileTerminal
#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit
#endif

/// A terminal with nothing of its own to show (no frame kept, the Mac's screen not read) drew a
/// made-up prompt on its grid card and grey bars on its page (2026-12-17). Both are one loading
/// mark now: a prompt and its cursor on a dot matrix, at the same place on the card and the page.
@Suite struct TerminalLoadingMarkTests {
    #if os(iOS)
    @Test func theMarkIsAPromptAndItsCursorOnTheMatrix() {
        let lit = TerminalLoadingGlyph.prompt + TerminalLoadingGlyph.cursor
        #expect(Set(lit).count == lit.count, "no dot twice")
        for cell in lit + TerminalLoadingGlyph.unlit {
            #expect((0 ..< TerminalLoadingGlyph.columns).contains(cell.column) && (0 ..< TerminalLoadingGlyph.rows).contains(cell.row))
        }
        #expect(lit.count + TerminalLoadingGlyph.unlit.count == TerminalLoadingGlyph.columns * TerminalLoadingGlyph.rows)
        // The chevron points right (its tip is its rightmost dot, on the middle row) and the
        // cursor lies on the bottom row, right of it.
        let tip = TerminalLoadingGlyph.prompt.max { $0.column < $1.column }
        #expect(tip == TerminalLoadingGlyph.Cell(3, 2))
        #expect(TerminalLoadingGlyph.cursor.allSatisfy { $0.row == TerminalLoadingGlyph.rows - 1 && $0.column > 3 })
        #expect(TerminalLoadingGlyph.size == CGSize(width: 78, height: 42))
        #expect(TerminalLoadingGlyph.path(lit).boundingBox == CGRect(origin: .zero, size: TerminalLoadingGlyph.size))
    }

    /// The card and the page place the mark with the same numbers, so it does not move in the
    /// zoom: the middle of the page between its top bar and its bottom chrome, between the side
    /// insets (Aziz, 2026-12-19: "ours should sit in the center"), never under the card's edge.
    @Test func theMarkSitsInTheMiddleOfThePage() {
        let aspect = TerminalCardCrop.cardAspect
        // The page's own cover ends where its bottom chrome begins; the card is the whole page.
        let page = TerminalLoadingGlyph.center(width: 402, height: 874 - 84, topInset: 110, leading: 0, trailing: 0, cardAspect: aspect)
        let card = TerminalLoadingGlyph.center(width: 402, height: 874, topInset: 110, bottomInset: 84, leading: 0, trailing: 0,
                                               cardAspect: aspect)
        #expect(page == card, "the card and the page agree: \(page) \(card)")
        #expect(abs(page.x - 201) < 0.001)
        #expect(abs(page.y - (110 + (874 - 84 - 110) / 2)) < 0.001, "between the bars: \(page.y)")
        #expect(page.y + TerminalLoadingGlyph.size.height / 2 < 402 * aspect, "inside what the card shows")
        // iPhone Duo open: the Workspaces list on the leading side, the strip on the trailing one.
        let duo = TerminalLoadingGlyph.center(width: 1000, height: 900, topInset: 80, bottomInset: 60, leading: 320, trailing: 60,
                                              cardAspect: aspect)
        let duoMiddle: CGFloat = 320 + (1000 - 320 - 60) / 2
        #expect(abs(duo.x - duoMiddle) < 0.001, "between the side insets: \(duo.x)")
        #expect(abs(duo.y - (80 + (900 - 60 - 80) / 2)) < 0.001)
        // A page taller than its card shows (a narrow band): the mark rises to stay on the card.
        let tall = TerminalLoadingGlyph.center(width: 300, height: 1400, topInset: 80, leading: 0, trailing: 0, cardAspect: aspect)
        #expect(abs(tall.y - (300 * aspect - TerminalLoadingGlyph.size.height / 2 - 12)) < 0.001, "\(tall.y)")
        // A top inset taller than the card's share of the page: the mark stays under the bar.
        let squat = TerminalLoadingGlyph.center(width: 100, height: 874, topInset: 400, leading: 0, trailing: 0, cardAspect: aspect)
        #expect(abs(squat.y - 400) < 0.001)
    }
    #endif

    /// The mark moves only for a wait: the link on its way, or up with the rows still to draw.
    @Test func theMarkMovesOnlyWhileThePageIsLoading() {
        #expect(TerminalConnectionState.connecting(mac: "Mac").marksLoading)
        #expect(TerminalConnectionState.reattaching(mac: nil).marksLoading)
        #expect(TerminalConnectionState.attached.marksLoading)
        #expect(!TerminalConnectionState.offline(mac: "Mac").marksLoading)
        #expect(!TerminalConnectionState.failed(message: "no").marksLoading)
    }

    #if os(iOS)
    /// Pixels of a picture that are not its ground (its first pixel), and how many are the yellow
    /// of the square SwiftUI draws for a view it cannot draw into a picture.
    private struct Drawn {
        var marks = 0
        var yellow = 0
        var bounds = CGRect.null

        /// `named`: the picture is kept beside the result, for a reader to see what was checked.
        @MainActor init(_ view: some View, size: CGSize, named name: String) throws {
            let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height).background(Color.black))
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            if let png = UIImage(cgImage: image).pngData() { Attachment.record(Array(png), named: name) }
            let width = image.width, height = image.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let context = try #require(CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let i = (y * width + x) * 4
                    let r = Int(bytes[i]), g = Int(bytes[i + 1]), b = Int(bytes[i + 2])
                    if r > 230, (180 ... 225).contains(g), b < 60 { yellow += 1 }
                    if r > 24 || g > 24 || b > 24 {
                        marks += 1
                        bounds = bounds.union(CGRect(x: CGFloat(x) / 2, y: CGFloat(y) / 2, width: 0.5, height: 0.5))
                    }
                }
            }
        }
    }

    /// A grid card's picture draws the mark (a still: nothing in it may be a moving system view),
    /// at the place asked for, and a page that waits adds its line under it without moving it.
    @MainActor @Test func aStillDrawsTheMarkAtRestWhereThePagePutsIt() throws {
        let page = CGSize(width: 402, height: 874)
        let center = TerminalLoadingGlyph.center(width: page.width, height: page.height, topInset: 110, leading: 0, trailing: 0,
                                                 cardAspect: TerminalCardCrop.cardAspect)
        func placed(animates: Bool) -> some View {
            TerminalLoadingMarkPlaced(color: .white, topInset: 110, leading: 0, trailing: 0, cardAspect: TerminalCardCrop.cardAspect, animates: animates)
                .cmuxMobileStill()
        }
        let card = try Drawn(placed(animates: false), size: page, named: "loading-mark-card.png")
        #expect(card.yellow == 0)
        #expect(card.marks > 400, "the dots are drawn: \(card.marks) pixels")
        let glyph = TerminalLoadingGlyph.size
        let expected = CGRect(x: center.x - glyph.width / 2, y: center.y - glyph.height / 2, width: glyph.width, height: glyph.height)
        #expect(abs(card.bounds.midX - expected.midX) <= 1 && abs(card.bounds.minY - expected.minY) <= 1, "\(card.bounds) at \(expected)")
        #expect(abs(card.bounds.width - glyph.width) <= 1.5 && abs(card.bounds.height - glyph.height) <= 1.5, "\(card.bounds.size)")
        // The waiting page: the same dots at the same place, and its line under them.
        let waiting = try Drawn(placed(animates: true), size: page, named: "loading-mark-page.png")
        #expect(waiting.yellow == 0, "a still of the moving mark draws no system view")
        #expect(abs(waiting.bounds.minY - card.bounds.minY) <= 0.5, "the dots did not move")
        #expect(waiting.bounds.maxY > card.bounds.maxY + 10, "the line under the mark is drawn")
        #expect(waiting.marks > card.marks)
    }
    #endif
}
