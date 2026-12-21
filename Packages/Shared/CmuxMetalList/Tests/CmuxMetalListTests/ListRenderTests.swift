@testable import CmuxMetalList
import CmuxMetalListCore
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// One row with a rounded card, a dot and a truncated line of text: what the render test draws twice, once through
/// Metal and once through CoreGraphics and CoreText directly.
final class GoldenRowPresenter: ListRowPresenter {
    static let text = "Metal list golden row: Ünïcödé glyphs, kerning (AV Wa To) and a tail that truncates"
    static let card = CGRect(x: 4, y: 4, width: 232, height: 36)
    static let dot = CGRect(x: 12, y: 18, width: 8, height: 8)
    static let textOrigin = CGPoint(x: 28, y: 27)
    static let textWidth: CGFloat = 180
    static let cardColor = ListColor(hex: 0xE5E5EA)
    static let dotColor = ListColor(hex: 0x0A84FF)
    let ink: ListColor
    let font = CTFontCreateUIFontForLanguage(.system, 13, nil)!
    /// The text's left end, points (the offset sweep moves it by fractions of a pixel).
    var textX: CGFloat = GoldenRowPresenter.textOrigin.x

    init(ink: ListColor = ListColor(hex: 0x1C1C1E)) { self.ink = ink }

    func layout(_ row: ListRow, into builder: inout ListDisplayBuilder) -> CGFloat {
        builder.rect(Self.card, fill: Self.cardColor, radius: 6)
        builder.rect(Self.dot, fill: Self.dotColor, radius: 4)
        let line = builder.line(Self.text, font: font, maxWidth: Self.textWidth)
        builder.text(line, at: CGPoint(x: textX, y: Self.textOrigin.y), color: ink)
        return 44
    }
}

struct PixelDiff {
    var mean: Double
    var max: Int
    /// Pixels with a channel more than 32/255 apart, as a fraction.
    var over32: Double
    var pixels: Int
}

func pixels(_ image: CGImage) -> [UInt8] {
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { raw in
        let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

func diff(_ a: [UInt8], _ b: [UInt8]) -> PixelDiff {
    precondition(a.count == b.count)
    var total = 0, maximum = 0, over = 0
    var index = 0
    while index < a.count {
        var pixelMax = 0
        for channel in 0..<4 {
            let d = abs(Int(a[index + channel]) - Int(b[index + channel]))
            total += d
            pixelMax = max(pixelMax, d)
        }
        maximum = max(maximum, pixelMax)
        if pixelMax > 32 { over += 1 }
        index += 4
    }
    let count = a.count / 4
    return PixelDiff(mean: Double(total) / Double(a.count), max: maximum, over32: Double(over) / Double(count), pixels: count)
}

/// Where two images differ by more than 32/255, one character per point (a digit: how many of that point's pixels,
/// capped at 9), with the worst pixel and both its values: what a fleet log shows when the artifacts do not come back.
func printDifferenceMap(_ name: String, _ a: [UInt8], _ b: [UInt8], width: Int, height: Int, scale: Int) {
    var worst = (x: 0, y: 0, d: -1)
    var cells = [[Int]](repeating: [Int](repeating: 0, count: width / scale), count: height / scale)
    for y in 0..<height {
        for x in 0..<width {
            let i = (y * width + x) * 4
            var d = 0
            for c in 0..<4 { d = max(d, abs(Int(a[i + c]) - Int(b[i + c]))) }
            if d > worst.d { worst = (x, y, d) }
            if d > 32, y / scale < cells.count, x / scale < cells[0].count { cells[y / scale][x / scale] += 1 }
        }
    }
    let i = (worst.y * width + worst.x) * 4
    print("METALLIST-MAP \(name) worst=(\(worst.x),\(worst.y)) d=\(worst.d) metal(bgra)=\(Array(a[i..<i + 4])) reference(bgra)=\(Array(b[i..<i + 4]))")
    for (row, line) in cells.enumerated() where line.contains(where: { $0 > 0 }) {
        let text = line.map { $0 == 0 ? "." : String(min(9, $0)) }.joined()
        print("METALLIST-MAP \(name) y=\(row) \(text)")
    }
}

/// The whole-image shift (in pixels, from -1 to 1 in quarters) that best lines `a` up with `b`, by mean difference:
/// tells a placement error from a shape difference in a fleet log.
func bestShift(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> String {
    func sample(_ x: Double, _ y: Double, _ c: Int) -> Double {
        let x0 = Int(x.rounded(.down)), y0 = Int(y.rounded(.down))
        let fx = x - Double(x0), fy = y - Double(y0)
        func at(_ x: Int, _ y: Int) -> Double {
            Double(a[(min(height - 1, max(0, y)) * width + min(width - 1, max(0, x))) * 4 + c])
        }
        let top = at(x0, y0) * (1 - fx) + at(x0 + 1, y0) * fx
        let bottom = at(x0, y0 + 1) * (1 - fx) + at(x0 + 1, y0 + 1) * fx
        return top * (1 - fy) + bottom * fy
    }
    var best = (dx: 0.0, dy: 0.0, mean: Double.infinity)
    for qx in -4...4 {
        for qy in -4...4 {
            let dx = Double(qx) / 4, dy = Double(qy) / 4
            var total = 0.0
            for y in 2..<(height - 2) {
                for x in 2..<(width - 2) {
                    total += abs(sample(Double(x) + dx, Double(y) + dy, 1) - Double(b[(y * width + x) * 4 + 1]))
                }
            }
            let mean = total / Double((width - 4) * (height - 4))
            if mean < best.mean { best = (dx, dy, mean) }
        }
    }
    return "dx=\(best.dx) dy=\(best.dy) mean=\(best.mean)"
}

/// Every glyph's pen in pixels, from the list's line and from the reference's own CTLine: which glyph a
/// difference map points at, and whether the two lay it out alike.
func printGlyphPens(_ presenter: GoldenRowPresenter, scale: CGFloat) {
    let line = ListTextLine.make(GoldenRowPresenter.text, font: presenter.font, maxWidth: GoldenRowPresenter.textWidth,
                                 fonts: ListFontRegistry())
    let ours = line.runs.flatMap(\.glyphs).map { (Double(GoldenRowPresenter.textOrigin.x) + $0.x) * Double(scale) }
    let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): presenter.font]
    let full = CTLineCreateWithAttributedString(NSAttributedString(string: GoldenRowPresenter.text, attributes: attributes))
    let token = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{2026}", attributes: attributes))
    let reference = CTLineCreateTruncatedLine(full, Double(GoldenRowPresenter.textWidth), .end, token) ?? full
    var theirs: [Double] = []
    for run in (CTLineGetGlyphRuns(reference) as? [CTRun]) ?? [] {
        var positions = [CGPoint](repeating: .zero, count: CTRunGetGlyphCount(run))
        CTRunGetPositions(run, CFRange(location: 0, length: positions.count), &positions)
        theirs += positions.map { (Double(GoldenRowPresenter.textOrigin.x) + Double($0.x)) * Double(scale) }
    }
    for index in 0..<max(ours.count, theirs.count) {
        let a = index < ours.count ? ours[index] : .nan, b = index < theirs.count ? theirs[index] : .nan
        print("METALLIST-PEN @\(Int(scale))x \(index) ours=\(a) floor=\(a.rounded(.down)) frac=\(a - a.rounded(.down)) reference=\(b)")
    }
}

/// The same row drawn by CoreGraphics and CoreText (the platform's own drawing), at `scale`.
func referenceImage(_ presenter: GoldenRowPresenter, scale: CGFloat, smoothing: Bool, quantize: Bool = true) -> CGImage {
    let width = Int(240 * scale), height = Int(44 * scale)
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.scaleBy(x: scale, y: scale)
    func upright(_ rect: CGRect) -> CGRect { CGRect(x: rect.minX, y: 44 - rect.maxY, width: rect.width, height: rect.height) }
    for (rect, color, radius) in [(GoldenRowPresenter.card, GoldenRowPresenter.cardColor, CGFloat(6)),
                                  (GoldenRowPresenter.dot, GoldenRowPresenter.dotColor, CGFloat(4))] {
        context.addPath(CGPath(roundedRect: upright(rect), cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.setFillColor(color.cgColor)
        context.fillPath()
    }
    let attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): presenter.font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): presenter.ink.cgColor,
    ]
    let full = CTLineCreateWithAttributedString(NSAttributedString(string: GoldenRowPresenter.text, attributes: attributes))
    let token = CTLineCreateWithAttributedString(NSAttributedString(string: "\u{2026}", attributes: attributes))
    let line = CTLineCreateTruncatedLine(full, Double(GoldenRowPresenter.textWidth), .end, token) ?? full
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    context.setAllowsFontSmoothing(smoothing)
    context.setShouldSmoothFonts(smoothing)
    context.setAllowsFontSubpixelPositioning(true)
    context.setShouldSubpixelPositionFonts(true)
    context.setAllowsFontSubpixelQuantization(quantize)
    context.setShouldSubpixelQuantizeFonts(quantize)
    context.textPosition = CGPoint(x: presenter.textX, y: 44 - GoldenRowPresenter.textOrigin.y)
    CTLineDraw(line, context)
    return context.makeImage()!
}

/// Where the test writes what it drew (`artifacts/metal-list/` at the repository root) for a fleet step to return.
func artifactsDirectory() -> URL {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<6 { url.deleteLastPathComponent() }
    url.appendPathComponent("artifacts/metal-list", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func writePNG(_ image: CGImage, _ name: String) {
    let url = artifactsDirectory().appendingPathComponent(name)
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}

func goldenImage(_ name: String) -> CGImage? {
    var url = URL(fileURLWithPath: #filePath)
    url.deleteLastPathComponent()
    url.appendPathComponent("Golden/\(name)")
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
}

/// The platform and OS release the golden images were made on (`Golden/golden.json`, `{"platform": "macOS",
/// "osMajor": 27}`): text rasterization changes between releases, so a golden is compared only where it was made.
func goldenMatchesThisOS() -> Bool {
    var url = URL(fileURLWithPath: #filePath)
    url.deleteLastPathComponent()
    url.appendPathComponent("Golden/golden.json")
    guard let data = try? Data(contentsOf: url),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let platform = json["platform"] as? String,
          let major = json["osMajor"] as? Int else { return false }
    #if os(macOS)
    let here = "macOS"
    #else
    let here = "iOS"
    #endif
    return platform == here && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == major
}

@Suite struct ListRenderTests {
    @MainActor func render(_ presenter: GoldenRowPresenter, scale: CGFloat, smoothing: Bool) throws -> CGImage {
        let surface = try #require(ListSurface(presenter: presenter, motion: .none, scale: scale))
        surface.engine.backgroundLayout = false
        surface.fontSmoothing = smoothing
        surface.backgroundColor = .white
        surface.engine.setViewport(width: 240, height: 44, scale: scale)
        surface.engine.apply(ListSnapshot(sections: [ListSection(id: "s", rows: [ListRow(id: "golden", content: 0)])]),
                             animated: false)
        let frame = surface.engine.frame(at: 1)
        #expect(frame.blankRows == 0)
        return try #require(surface.renderImage(frame))
    }

    /// The row Metal draws matches CoreGraphics and CoreText drawing the same row: text (shaping, truncation,
    /// glyph shapes and positions) and rounded rectangles, within a few levels of antialiasing.
    @MainActor @Test func aRowMatchesThePlatformsOwnDrawing() throws {
        let presenter = GoldenRowPresenter()
        let os = ProcessInfo.processInfo.operatingSystemVersion
        print("METALLIST-OS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
        for scale in [CGFloat(2), 3] {
            let metal = try render(presenter, scale: scale, smoothing: false)
            let reference = referenceImage(presenter, scale: scale, smoothing: false)
            let result = diff(pixels(metal), pixels(reference))
            let name = "row-light@\(Int(scale))x"
            writePNG(metal, "\(name)-metal.png")
            writePNG(reference, "\(name)-reference.png")
            print("METALLIST-PIXELS \(name) mean=\(result.mean) max=\(result.max) over32=\(result.over32)")
            if result.over32 > 0 {
                printDifferenceMap(name, pixels(metal), pixels(reference), width: metal.width, height: metal.height,
                                   scale: Int(scale))
                let exact = referenceImage(presenter, scale: scale, smoothing: false, quantize: false)
                let unquantized = diff(pixels(metal), pixels(exact))
                print("METALLIST-PIXELS \(name) against-unquantized mean=\(unquantized.mean) max=\(unquantized.max) over32=\(unquantized.over32)")
                print("METALLIST-SHIFT \(name) \(bestShift(pixels(metal), pixels(reference), width: metal.width, height: metal.height))")
                printGlyphPens(presenter, scale: scale)
            }
            #expect(result.mean < 1.0, "mean channel difference \(result.mean) at \(scale)x")
            #expect(result.over32 < 0.003, "\(result.over32) of pixels differ by more than 32/255 at \(scale)x")
            if let golden = goldenImage("\(name).png"), goldenMatchesThisOS() {
                let againstGolden = diff(pixels(metal), pixels(golden))
                print("METALLIST-GOLDEN \(name) mean=\(againstGolden.mean) max=\(againstGolden.max)")
                #expect(againstGolden.mean < 0.5)
            }
        }
    }

    /// Text whose line starts on a pixel lands on exactly the pixels CoreGraphics' own drawing puts it on, from any
    /// pixel (12 of them: every phase at 2x and 3x). A line starting between pixels can put a glyph one
    /// quantization step off CoreGraphics' choice (measured on the fleet, macOS 27: 42 of 128 sub-pixel origins at
    /// 2x, 19 of 128 at 3x, at most one glyph step); that part is measured and bounded, not matched.
    @MainActor @Test func textLandsOnThePlatformsPixelsAtEveryOffset() throws {
        for scale in [CGFloat(2), 3] {
            let presenter = GoldenRowPresenter()
            let surface = try #require(ListSurface(presenter: presenter, motion: .none, scale: scale))
            surface.engine.backgroundLayout = false
            surface.fontSmoothing = false
            surface.backgroundColor = .white
            surface.engine.setViewport(width: 240, height: 44, scale: scale)
            surface.engine.apply(ListSnapshot(sections: [ListSection(id: "s", rows: [ListRow(id: "golden", content: 0)])]),
                                 animated: false)
            var time = 1.0
            func compare(_ x: CGFloat) throws -> PixelDiff {
                presenter.textX = x
                surface.engine.invalidateAllRows()
                time += 1
                let metal = try #require(surface.renderImage(surface.engine.frame(at: time)))
                return diff(pixels(metal), pixels(referenceImage(presenter, scale: scale, smoothing: false)))
            }
            var aligned: [String] = []
            for j in 0..<12 {
                let result = try compare(GoldenRowPresenter.textOrigin.x + CGFloat(j) / scale)
                if result.over32 > 0 { aligned.append("\(j)px:\(result.max)") }
            }
            var off = 0, worstMean = 0.0, worstMax = 0
            for k in 0..<128 {
                let result = try compare(GoldenRowPresenter.textOrigin.x + CGFloat(k) / (128 * scale))
                if result.over32 > 0 { off += 1 }
                worstMean = max(worstMean, result.mean)
                worstMax = max(worstMax, result.max)
            }
            print("METALLIST-SWEEP @\(Int(scale))x pixel origins that differ: \(aligned.count) \(aligned.joined(separator: " ")); "
                + "sub-pixel origins that differ: \(off)/128, worst mean=\(worstMean) max=\(worstMax)")
            #expect(aligned.isEmpty, "text on a pixel origin differs from CoreGraphics at \(scale)x: \(aligned)")
            #expect(worstMean < 0.6, "a sub-pixel origin's mean difference \(worstMean) at \(scale)x")
        }
    }

    /// The Mac's font smoothing: dark ink is rasterized dark-on-light (the atlas inverts it to coverage), so its
    /// weight matches CoreText smoothing the same ink on the same card.
    @MainActor @Test func smoothedTextFollowsItsInk() throws {
        #if os(macOS)
        for ink in [ListColor(hex: 0x1C1C1E)] {
            let presenter = GoldenRowPresenter(ink: ink)
            let metal = try render(presenter, scale: 2, smoothing: true)
            let reference = referenceImage(presenter, scale: 2, smoothing: true)
            let result = diff(pixels(metal), pixels(reference))
            print("METALLIST-PIXELS smoothed mean=\(result.mean) max=\(result.max) over32=\(result.over32)")
            writePNG(metal, "row-smoothed-metal.png")
            writePNG(reference, "row-smoothed-reference.png")
            #expect(result.mean < 2.0)
        }
        #endif
    }

    @Test func atlasKeysAreDistinctForDistinctGlyphs() {
        var keys = Set<UInt64>()
        var count = 0
        for font in [UInt16(0), 1, 7, 300, .max] {
            for glyph in [UInt16(0), 1, 2, 255, 256, 4_095, .max] {
                for subpixel in 0..<ListGlyphAtlas.subpixelSteps {
                    for light in [false, true] {
                        keys.insert(ListGlyphAtlas.key(font: font, glyph: glyph, subpixel: subpixel, lightInk: light))
                        count += 1
                    }
                }
            }
        }
        #expect(keys.count == count)
        #expect(ListTag("chevron") == ListTag("chevron"))
        #expect(ListTag("chevron") != ListTag("badge"))
        #expect(ListTag("").rawValue != 0)
        #expect(ListTag.text("title") != ListTag("title"))
    }

    @Test func layoutKeysChangeWithEverythingALayoutReads() {
        let base = ListLayoutKey(contentHash: 1, width: 240, scale: 2, appearance: ListAppearance(), state: [])
        var keys = Set([base])
        var changed = base; changed.contentHash = 2; keys.insert(changed)
        changed = base; changed.width = 241; keys.insert(changed)
        changed = base; changed.scale = 3; keys.insert(changed)
        changed = base; changed.appearance.isDark = true; keys.insert(changed)
        changed = base; changed.appearance.contentSizeCategory = "UICTContentSizeCategoryXL"; keys.insert(changed)
        changed = base; changed.state = .selected; keys.insert(changed)
        changed = base; changed.state = .hovered; keys.insert(changed)
        #expect(keys.count == 8)
    }

    @Test func quadsAreLaidOutAsTheShaderReadsThem() {
        #expect(MemoryLayout<ListQuad>.stride == 128)
        #expect(MemoryLayout<ListQuad>.offset(of: \.clip) == 64)
        #expect(MemoryLayout<ListQuad>.offset(of: \.fade) == 80)
        #expect(MemoryLayout<ListQuad>.offset(of: \.corners) == 108)
        #expect(MemoryLayout<ListQuad>.offset(of: \.kind) == 112)
    }

    @Test func textTruncatesWithTheTailEllipsisThePlatformUses() {
        let fonts = ListFontRegistry()
        let font = CTFontCreateUIFontForLanguage(.system, 13, nil)!
        let line = ListTextLine.make(GoldenRowPresenter.text, font: font, maxWidth: 120, fonts: fonts)
        #expect(line.isTruncated)
        #expect(line.width <= 120)
        let whole = ListTextLine.make("Short", font: font, maxWidth: 120, fonts: fonts)
        #expect(!whole.isTruncated)
        // Emoji and CJK fall back to other fonts, each registered once.
        let mixed = ListTextLine.make("Build 🚀 修正", font: font, fonts: fonts)
        #expect(mixed.runs.count >= 2)
        #expect(fonts.count >= 2)
    }

    @MainActor @Test func benchRecordTakesThePhasesNumbers() {
        let stats = ListFrameStats()
        stats.begin()
        var frame = ListFrame()
        frame.visitedRows = 20
        for tick in 0..<120 {
            stats.recordFrame(started: Double(tick) / 120, cpuMs: 1.5, frame: frame, quads: 400)
            stats.recordPresented(Double(tick) / 120 + (tick == 60 ? 0.02 : 0))
        }
        var record = ListBenchRecord(platform: "mac", renderer: "metal", fixture: "n50", appearance: "light", phase: "fling")
        stats.end(into: &record, refreshInterval: 1.0 / 120, counters: ListEngineCounters())
        #expect(record.frames == 120)
        #expect(record.blankFrames == 0)
        #expect(record.hitches == 1)
        #expect(record.mainCpuP95 == 1.5)
        #expect(record.counters["visitedRowsP95"] == 20)
        #expect(record.line.hasPrefix("LISTBENCH {"))
    }
}

#if os(macOS)
@Suite struct MacListViewTests {
    @MainActor @Test func visibleRowsAreOutlineRowsWithRotorsActionsAndRename() throws {
        let view = try #require(MetalListView(presenter: ListFixturePresenter(), motion: .none))
        view.engine.backgroundLayout = false
        view.setFrameSize(NSSize(width: 260, height: 600))
        view.apply(ListFixture.make(count: 500).snapshot(), animated: false)
        _ = view.engine.frame(at: 1)
        let rows = try #require(view.accessibilityChildren() as? [NSAccessibilityElement])
        #expect(rows.count == view.engine.drawnRows.count)
        #expect(rows.allSatisfy { $0.accessibilityRole() == .row })
        #expect(view.accessibilityRole() == .outline)
        #expect(view.accessibilityCustomRotors().map(\.label).contains("Groups"))
        let workspace = try #require(view.engine.drawnRows.first { $0.row?.kind == ListFixture.RowKind.workspace })
        let element = try #require(rows.first { ($0 as? ListRowElement)?.rowID == workspace.id })
        #expect(element.accessibilityCustomActions()?.map(\.name).contains("Rename") == true)

        var renamed: (String, CGRect)?
        view.onRename = { renamed = ($0, $1) }
        #expect(view.beginRename(workspace.id))
        #expect(renamed?.0 == workspace.id)
        #expect(view.engine.renamingID == workspace.id)
        #expect((renamed?.1.minY ?? -1) >= workspace.origin.y)
        let hidden = view.engine.frame(at: 2).rows.first { $0.id == workspace.id }?.hidden
        #expect(hidden?.contains(.text("title")) == true)
        view.endRename()
        #expect(view.engine.renamingID == nil)
        // The view never takes focus by itself.
        #expect(!view.acceptsFirstResponder)
    }

    @Test func symbolsRasterizeAtTheScreensScale() throws {
        let image = try #require(macSymbolImage(ListSymbol("chevron.down", pointSize: 10), 2))
        #expect(image.width > 10 && image.height > 4)
    }
}
#endif

#if os(iOS)
@Suite struct PhoneListViewTests {
    @MainActor @Test func visibleRowsAreElementsWithRotorsActionsAndRename() throws {
        let view = try #require(MetalListView(presenter: ListFixturePresenter(), motion: .none))
        view.engine.backgroundLayout = false
        view.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        view.layoutIfNeeded()
        view.apply(ListFixture.make(count: 500).snapshot(), animated: false)
        _ = view.engine.frame(at: 1)
        // The scroll view's content is the list's height, so UIKit scrolls it.
        #expect(abs(Double(view.scrollView.contentSize.height) - view.engine.contentHeight) < 0.5)
        let rows = try #require(view.accessibilityElements as? [ListRowAccessibilityElement])
        #expect(rows.count == view.engine.drawnRows.count)
        #expect(!view.isAccessibilityElement)
        #expect(view.accessibilityCustomRotors?.map(\.name).contains("Groups") == true)
        let workspace = try #require(view.engine.drawnRows.first { $0.row?.kind == ListFixture.RowKind.workspace })
        let element = try #require(rows.first { $0.rowID == workspace.id })
        #expect(element.accessibilityTraits.contains(.button))
        #expect(element.accessibilityCustomActions?.map(\.name).contains("Rename") == true)

        var renamed: (String, CGRect)?
        view.onRename = { renamed = ($0, $1) }
        #expect(view.beginRename(workspace.id))
        #expect(renamed?.0 == workspace.id)
        #expect((renamed?.1.minY ?? -1) >= workspace.origin.y)
        let hidden = view.engine.frame(at: 2).rows.first { $0.id == workspace.id }?.hidden
        #expect(hidden?.contains(.text("title")) == true)
        view.endRename()
        #expect(view.engine.renamingID == nil)
        // The view never takes focus by itself.
        #expect(!view.canBecomeFirstResponder)
    }

    @Test func symbolsRasterizeAtTheScreensScale() throws {
        let image = try #require(iosSymbolImage(ListSymbol("chevron.down", pointSize: 10), 3))
        #expect(image.width > 10 && image.height > 4)
    }
}
#endif
