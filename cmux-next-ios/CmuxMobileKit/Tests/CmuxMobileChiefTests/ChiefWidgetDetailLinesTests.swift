#if DEBUG && os(iOS)
import CmuxHomeCore
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileChief

/// The big button's detail line on the iPhone breaks only between its " · " phrases (Chief widgets round 3:
/// the dev-build card drew "cmd-enter-steer · 6a2e569 · built 4 min" / "ago"). The detail view is measured as
/// SwiftUI lays it out, at many widths, and the dev-build card is drawn in both looks for the PR.
@MainActor
@Suite struct ChiefWidgetDetailLinesTests {
    static let font = UIFont.preferredFont(forTextStyle: .footnote)

    static func measure(_ line: String) -> Double {
        Double(ceil((line as NSString).size(withAttributes: [.font: font]).width))
    }

    static func fitted(_ detail: String, width: CGFloat) -> CGSize {
        let host = UIHostingController(rootView: ChiefWidgetDetailLines(detail: detail).font(.footnote))
        return host.sizeThatFits(in: CGSize(width: width, height: 10_000))
    }

    static func lineCount(_ size: CGSize) -> Int { Int((size.height / font.lineHeight).rounded()) }

    static var details: [String] {
        ChiefWidgetCatalog.all.flatMap { $0.variants.flatMap { $0.widget.actions.compactMap(\.detail) } }
    }

    /// The reported case: at a width too narrow for the whole line, the detail goes on two lines split
    /// between phrases ("cmd-enter-steer · 6a2e569" / "built 4 min ago"), never inside "built 4 min ago".
    @Test func theDevBuildDetailSplitsBetweenPhrases() {
        let detail = "cmd-enter-steer · 6a2e569 · built 4 min ago"
        let first = Self.measure("cmd-enter-steer · 6a2e569")
        let width = CGFloat(first + 12)
        #expect(Self.measure(detail) > Double(width), "the test width must be too narrow for one line")
        #expect(ChiefWidgetPhrases.pick(detail, width: Double(width), measure: Self.measure)
            == ["cmd-enter-steer · 6a2e569", "built 4\u{00A0}min ago"])
        let size = Self.fitted(detail, width: width)
        #expect(Self.lineCount(size) == 2, "\(size)")
        #expect(size.width <= width + 1, "\(size) at \(width)")
    }

    /// Every detail in the gallery, at widths from a narrow card to a wide one: SwiftUI's pick never runs
    /// past the width, never takes more than two lines, and takes as many lines as the shared rule says.
    @Test func everyDetailFitsItsWidthOnWholePhrases() {
        for detail in Self.details {
            for width in stride(from: CGFloat(140), through: 320, by: 30) {
                let size = Self.fitted(detail, width: width)
                let lines = Self.lineCount(size)
                #expect(lines >= 1 && lines <= 2, "\(detail) at \(width): \(size)")
                // The last layout (the first phrase alone) truncates; every other one fits.
                let layouts = ChiefWidgetPhrases.layouts(detail)
                let picked = ChiefWidgetPhrases.pick(detail, width: Double(width), measure: Self.measure)
                if picked != layouts.last { #expect(size.width <= width + 1, "\(detail) at \(width): \(size)") }
                // Text measured here and by SwiftUI can differ by a point: compare only away from an edge.
                let narrower = ChiefWidgetPhrases.pick(detail, width: Double(width) - 3, measure: Self.measure)
                let wider = ChiefWidgetPhrases.pick(detail, width: Double(width) + 3, measure: Self.measure)
                if narrower == wider { #expect(lines == picked.count, "\(detail) at \(width): \(size) vs \(picked)") }
            }
        }
    }

    /// The phone's dozen fit whole on an iPhone: no detail drops a phrase at the big button's width on a
    /// 402-point screen (the card 374 wide, less its padding, glyph and arrow).
    @Test func thePhoneDetailsKeepEveryPhraseOnAnIPhone() {
        // 374 card - 2 x 16 card padding - 2 x 18 button padding - 28 glyph - 20 arrow.
        let width: Double = 258
        for useCase in ChiefWidgetCatalog.phone {
            for detail in useCase.variants.flatMap({ $0.widget.actions.compactMap(\.detail) }) {
                let picked = ChiefWidgetPhrases.pick(detail, width: width, measure: Self.measure)
                #expect(picked.joined(separator: ChiefWidgetPhrases.separator).count
                            == ChiefWidgetPhrases.phrases(detail).joined(separator: ChiefWidgetPhrases.separator).count,
                        "\(useCase.id): \(detail) → \(picked)")
                #expect(picked.allSatisfy { Self.measure($0) <= width }, "\(useCase.id): \(detail) → \(picked) is cut at \(width)")
            }
        }
    }

    /// The two cards that wrapped inside a phrase (the dev build's button detail, the compact approve card's
    /// subtitle "… · saves $3.80/day") as drawn, in both looks, at an iPhone 17's and an iPhone SE's card
    /// width, attached to the result bundle for the PR. A blank capture fails.
    @Test(arguments: [("dev-build", 0), ("approve", 1)])
    func recordTheCardsThatWrapped(useCase: String, variant: Int) throws {
        let widget = try #require(ChiefWidgetCatalog.useCase(useCase)?.variants[variant].widget)
        for width in [CGFloat(374), 347] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let image = Self.render(ChiefWidgetCard(widget: widget), width: width, style: style)
                let look = style == .dark ? "dark" : "light"
                #expect(Self.inkFraction(image, dark: style == .dark) > 0.005, "the \(look) shot draws text")
                if let png = image.pngData() { Attachment.record(png, named: "detail-lines-\(widget.id)-\(Int(width))-\(look).png") }
            }
        }
    }

    static func render(_ view: some View, width: CGFloat, style: UIUserInterfaceStyle) -> UIImage {
        let host = UIHostingController(rootView: view.padding(14))
        host.overrideUserInterfaceStyle = style
        let size = host.sizeThatFits(in: CGSize(width: width + 28, height: 10_000))
        let rect = CGRect(origin: .zero, size: size)
        let window = UIWindow(frame: rect)
        window.overrideUserInterfaceStyle = style
        window.rootViewController = host
        window.isHidden = false
        host.view.frame = rect
        host.view.backgroundColor = style == .dark ? .black : .white
        window.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        // `drawHierarchy` draws nothing in the test host, so render the layer tree under the window's look.
        let image = UIGraphicsImageRenderer(bounds: rect, format: format).image { context in
            (style == .dark ? UIColor.black : UIColor.white).setFill()
            context.fill(rect)
            window.traitCollection.performAsCurrent { host.view.layer.render(in: context.cgContext) }
        }
        window.isHidden = true
        return image
    }

    /// The share of pixels far from the background: light ink on black, dark ink on white.
    static func inkFraction(_ image: UIImage, dark: Bool) -> Double {
        guard let cg = image.cgImage else { return 0 }
        let width = cg.width, height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return 0 }
        var ink = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let luma = (Int(pixels[index]) + Int(pixels[index + 1]) + Int(pixels[index + 2])) / 3
            if dark ? luma > 180 : luma < 75 { ink += 1 }
        }
        return Double(ink) / Double(width * height)
    }
}
#endif
