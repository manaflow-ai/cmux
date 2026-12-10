import AppKit
import CmuxAgentBrands
@testable import CmuxNextDesign
import Foundation
import Testing

/// Padding rules for the agent marks (Lawrence 2026-12-05 on the marks in tabs, menus and rows: "problem for a lot
/// of them is not enough padding; think from first principles and make it better"): every mark under every
/// ``MarkPaddingRule``, the tight crop first, drawn by the app's renderer as grids and as a menu, a tab strip and
/// 1x pixels, light and dark, with each rule's numbers. Written under `mark-padding-gallery/`, bundled to
/// `mark-padding-gallery.tar`. Samples to choose from; it asserts no taste. `CMUX_TEST_REQUIRE_GUI=1`.
@MainActor @Suite(.serialized) struct AAMarkPaddingGalleryTests {
    /// A `side` x `side` coverage mask of the cells `inside` holds (cell centers in 0...1, y down).
    static func ink(side: Int = 128, crop: CGRect? = nil, _ inside: (CGFloat, CGFloat) -> Bool) throws -> MarkInk {
        var coverage = [UInt8](repeating: 0, count: side * side)
        for row in 0..<side {
            for col in 0..<side where inside((CGFloat(col) + 0.5) / CGFloat(side), (CGFloat(row) + 0.5) / CGFloat(side)) {
                coverage[row * side + col] = 255
            }
        }
        return try #require(MarkInk(coverage: coverage, side: side, crop: crop))
    }

    /// The distance of a point from the mask's center.
    static func radius(_ x: CGFloat, _ y: CGFloat) -> CGFloat {
        let dx: CGFloat = x - 0.5
        let dy: CGFloat = y - 0.5
        return (dx * dx + dy * dy).squareRoot()
    }

    /// The source view box of every mark, by art name (`claude`, `hermes.small`), from `design/agent-icons/svg`.
    static func sourceBoxes() throws -> [String: CGRect] {
        let folder = AANestedGroupsGalleryTests.repoRoot.appending(path: "design/agent-icons/svg")
        var boxes: [String: CGRect] = [:]
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where url.pathExtension == "svg" {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard let start = text.range(of: "viewBox=\""), let end = text[start.upperBound...].firstIndex(of: "\"") else { continue }
            let numbers = text[start.upperBound..<end].split(whereSeparator: { $0 == " " || $0 == "," }).compactMap { Double($0) }
            guard numbers.count == 4 else { continue }
            boxes[url.deletingPathExtension().lastPathComponent] = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
        }
        return boxes
    }

    @Test func aMaskMeasuresItsBoxAreaHullAndCentroid() throws {
        let square = try Self.ink { x, y in x >= 0.25 && x < 0.75 && y >= 0.25 && y < 0.75 }
        #expect(abs(square.box.width - 0.5) < 0.01 && abs(square.box.height - 0.5) < 0.01)
        #expect(abs(square.area - 0.25) < 0.005)
        #expect(abs(square.hull - 0.25) < 0.005)
        #expect(abs(square.centroid.x - 0.5) < 0.005 && abs(square.centroid.y - 0.5) < 0.005)
        // A ring's hull is its disc; its ink is not.
        let ring = try Self.ink { x, y in
            let radius = Self.radius(x, y)
            return radius < 0.4 && radius >= 0.3
        }
        #expect(abs(ring.hull - 0.5027) < 0.03)
        #expect(ring.area < 0.25)
        // A right triangle's mass sits toward its corner, off the box's center.
        let triangle = try Self.ink { x, y in x >= 0.2 && y < 0.8 && y >= x }
        #expect(triangle.centroid.x < triangle.box.midX - 0.05)
        #expect(triangle.centroid.y > triangle.box.midY + 0.05)
    }

    @Test func aKeylineSortsShapesAndDrawsADiscLargerThanASquare() throws {
        let square = try Self.ink { x, y in x >= 0.25 && x < 0.75 && y >= 0.25 && y < 0.75 }
        let disc = try Self.ink { x, y in Self.radius(x, y) < 0.4 }
        let triangle = try Self.ink { x, y in
            let reach: CGFloat = (y - 0.1) / 2
            let off: CGFloat = abs(x - 0.5)
            return y < 0.9 && y >= 0.1 && off < reach
        }
        let bar = try Self.ink { x, y in x >= 0.1 && x < 0.9 && y >= 0.4 && y < 0.6 }
        #expect(MarkShapeClass(square) == .square)
        #expect(MarkShapeClass(disc) == .round)
        #expect(MarkShapeClass(triangle) == .point)
        #expect(MarkShapeClass(bar) == .long)
        for rule in [MarkPaddingRule.keyline, .envelope] {
            let squareSide = rule.placement(of: square, slot: 14).placed(square.box).width
            let discSide = rule.placement(of: disc, slot: 14).placed(disc.box).width
            let triangleSide = rule.placement(of: triangle, slot: 14).placed(triangle.box).height
            #expect(discSide > squareSide + 0.03, "\(rule.rawValue)")
            #expect(triangleSide > discSide + 0.03, "\(rule.rawValue)")
        }
        // Uniform ignores the shape.
        #expect(abs(MarkPaddingRule.uniform.placement(of: disc, slot: 14).placed(disc.box).width - 0.75) < 0.001)
        #expect(abs(MarkPaddingRule.uniform.placement(of: bar, slot: 14).placed(bar.box).width - 0.75) < 0.001)
    }

    @Test func currentDrawsTheOwnersCropAcrossTheSlotAndTabsDrewItSmaller() throws {
        let crop = CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.6)
        let mark = try Self.ink(crop: crop) { x, y in x >= 0.15 && x < 0.65 && y >= 0.25 && y < 0.75 }
        let menu = MarkPaddingRule.current.placement(of: mark, slot: 14).placed(crop)
        #expect(abs(menu.minX) < 0.001 && abs(menu.minY) < 0.001 && abs(menu.width - 1) < 0.001)
        let tab = MarkPaddingRule.current.placement(of: mark, slot: 15, legacyFill: 0.82).placed(crop)
        #expect(abs(tab.width - 0.82) < 0.001 && abs(tab.midX - 0.5) < 0.001 && abs(tab.midY - 0.5) < 0.001)
        // No crop: the square on the ink.
        let bare = try Self.ink { x, y in x >= 0.3 && x < 0.7 && y >= 0.4 && y < 0.6 }
        #expect(abs(MarkPaddingRule.current.placement(of: bare, slot: 14).placed(bare.box).width - 1) < 0.001)
    }

    @Test func sizeRulesPadALargeSlotMoreAndThePixelFitLandsOnPixels() throws {
        // Off center and wider than tall, so its width is the side the rules size.
        let block = try Self.ink { x, y in x >= 0.2 && x < 0.7 && y >= 0.3 && y < 0.72 }
        for rule in [MarkPaddingRule.sizeAware, .envelopeSnap] {
            let small = rule.placement(of: block, slot: 12).placed(block.box).width
            let large = rule.placement(of: block, slot: 32).placed(block.box).width
            #expect(small > large + 0.04, "\(rule.rawValue)")
        }
        for (slot, pixelsPerPoint) in [(CGFloat(14), CGFloat(1)), (14, 2), (15, 2), (32, 2)] {
            let pixels = slot * pixelsPerPoint
            let box = MarkPaddingRule.envelopeSnap.placement(of: block, slot: slot, pixelsPerPoint: pixelsPerPoint).placed(block.box)
            let left = box.minX * pixels, width = box.width * pixels
            #expect(abs(width - width.rounded()) < 0.01, "\(slot) pt at \(pixelsPerPoint)x: \(width) px wide")
            #expect(abs(left - left.rounded()) < 0.01, "\(slot) pt at \(pixelsPerPoint)x: left edge at \(left) px")
        }
    }

    /// No padding rule lets a catalog mark's ink leave its slot, in either style, at the sizes cmux draws.
    @Test func everyRuleKeepsEveryMarkInsideItsSlot() throws {
        let bench = MarkPaddingBench(sourceBoxes: try Self.sourceBoxes())
        for brand in AgentBrandID.allCases {
            for (slot, style) in [(CGFloat(12), AgentBrandStyle.mono), (14, .brand), (15, .mono), (32, .brand)] {
                let ink = try #require(bench.ink(brand, pointSize: slot, style: style), "\(brand) draws no ink at \(slot) pt")
                for rule in MarkPaddingRule.allCases {
                    let placement = try #require(bench.placement(brand, rule: rule, slot: slot, style: style))
                    let box = placement.placed(ink.box)
                    let inside = box.minX >= -0.02 && box.minY >= -0.02 && box.maxX <= 1.02 && box.maxY <= 1.02
                    #expect(inside, "\(brand) under \(rule.rawValue) at \(slot) pt spans \(box)")
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let packageRoot = AANestedGroupsGalleryTests.packageRoot
        let out = packageRoot.appending(path: "mark-padding-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let bench = MarkPaddingBench(sourceBoxes: try Self.sourceBoxes())
        for dark in [false, true] {
            let appearance = dark ? "dark" : "light"
            let sheet = MarkPaddingSheet(dark: dark, bench: bench)
            try AAGroupHeaderDensityGalleryTests.write(try #require(sheet.grid(MarkPaddingSheet.harnesses)),
                                                       to: out.appending(path: "grid-harnesses-\(appearance).png"))
            try AAGroupHeaderDensityGalleryTests.write(try #require(sheet.grid(MarkPaddingSheet.providers)),
                                                       to: out.appending(path: "grid-providers-\(appearance).png"))
            try AAGroupHeaderDensityGalleryTests.write(try #require(sheet.mocks()), to: out.appending(path: "mocks-\(appearance).png"))
        }
        let report = MarkPaddingReport(bench: bench)
        let everyMark = AgentBrandID.allCases
        let text = [
            "ALL \(everyMark.count) MARKS",
            report.summary(brands: everyMark, slot: 14, style: .mono),
            "",
            report.summary(brands: everyMark, slot: 14, style: .brand),
            "",
            report.summary(brands: everyMark, slot: 32, style: .brand),
            "",
            "HARNESS MARKS AND TOOLS (\(MarkPaddingSheet.harnesses.count))",
            report.summary(brands: MarkPaddingSheet.harnesses, slot: 14, style: .mono),
            report.tables(brands: everyMark, slot: 14, style: .mono),
        ].joined(separator: "\n")
        try text.write(to: out.appending(path: "report.txt"), atomically: true, encoding: .utf8)
        print(text)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = packageRoot
        tar.arguments = ["cf", "mark-padding-gallery.tar", "mark-padding-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
