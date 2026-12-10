import AppKit
import CmuxAgentBrands
import CmuxNextDesign
@testable import CmuxNextTabs
import Foundation
import Testing

/// Gallery of every chat harness's mark where cmux draws it (Lawrence 2026-12-05: "we need better logo for
/// antigravity chats tabs"): the real tab strip with one agent chat per harness, light and dark, the
/// Antigravity tab active and inactive; and a sheet of each harness's mark at the sizes cmux draws it, in
/// the tab's tint (tabs, group chips, hover cards) and in the brand colors (iPhone chat avatars and
/// rows, account rows, the composer's harness chip), on light and dark. Each tab's mark is resolved
/// from the harness id as the app resolves it (`AgentBrandCatalog.brand(for:)`), so the same file shows
/// a build's real marks before and after a catalog change. Written under `harness-marks-gallery/`,
/// bundled to `harness-marks-gallery.tar`. Screens only; it asserts no taste. `CMUX_TEST_REQUIRE_GUI=1`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AAHarnessMarksGalleryTests {
    /// Harness ids as chats report them, with the name a person reads.
    static let harnesses: [(id: String, name: String)] = [
        ("claude", "Claude Code"), ("codex", "Codex"), ("gemini", "Gemini CLI"), ("opencode", "OpenCode"),
        ("pi", "Pi"), ("cursor-agent", "Cursor"), ("agy", "Antigravity"), ("openclaw", "OpenClaw"),
    ]
    static let stripSize = CGSize(width: 1240, height: TabStripView.preferredHeight)
    static let scale: CGFloat = 3

    static func icon(_ harness: String) -> TabIcon {
        AgentBrandCatalog.brand(for: harness).flatMap { AgentBrandCatalog.spec(for: $0) != nil ? .agentMark($0.rawValue) : nil }
            ?? .icon(.taskAi)
    }

    static func strip(dark: Bool, selected: String) throws -> CGImage {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: 100, y: 100), size: stripSize), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        defer { window.close() }
        let root = NSView(frame: NSRect(origin: .zero, size: stripSize))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root
        root.layer?.backgroundColor = (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.96, alpha: 1)).cgColor
        let model = TabStripModel(tabs: harnesses.map { TabItem(id: TabID($0.id), title: $0.name, icon: icon($0.id)) },
                                  selectedID: TabID(selected))
        let strip = TabStripView(model: model)
        strip.dragsWindowFromEmptySpace = false
        strip.frame = root.bounds
        root.addSubview(strip)
        window.orderFrontRegardless()
        strip.windowMain.changed(isMain: true)
        root.layoutSubtreeIfNeeded()
        for view in AANestedGroupsGalleryTests.all(root) {
            view.layoutSubtreeIfNeeded()
            view.layer?.removeAllAnimations()
            view.needsDisplay = true
            view.displayIfNeeded()
        }
        CATransaction.flush()
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(stripSize.width * scale), pixelsHigh: Int(stripSize.height * scale),
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = root.bounds.size
        root.cacheDisplay(in: root.bounds, to: rep)
        return try #require(rep.cgImage)
    }

    /// Tint sizes: group chip and small tab (12), tab (the strip's icon size), hover card (20). Brand
    /// sizes: composer chip (15), sidebar/new-tab (16), chat list (20), chat header (22), avatar (32).
    static let tintSizes: [CGFloat] = [12, TabStripMetrics.standard.iconSize, 20]
    static let brandSizes: [CGFloat] = [15, 16, 20, 22, 32]

    static func sheet(dark: Bool) throws -> CGImage {
        let label: CGFloat = 120, cell: CGFloat = 44, row: CGFloat = 44
        let columns = tintSizes.count + brandSizes.count
        let size = CGSize(width: label + CGFloat(columns) * cell + 16, height: CGFloat(harnesses.count + 1) * row)
        let context = try #require(CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        // Top-left origin, as AppKit's flipped views.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(dark ? NSColor(white: 0.12, alpha: 1).cgColor : NSColor(white: 0.97, alpha: 1).cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        let ink = dark ? NSColor(white: 0.92, alpha: 1) : NSColor(white: 0.12, alpha: 1)
        let graphics = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        defer { NSGraphicsContext.restoreGraphicsState() }
        let font = NSFont.systemFont(ofSize: 11)
        func text(_ string: String, at point: CGPoint) {
            NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: ink.withAlphaComponent(0.7)]).draw(at: point)
        }
        let headers = tintSizes.map { "tint \(Int($0))" } + brandSizes.map { "brand \(Int($0))" }
        for (index, header) in headers.enumerated() { text(header, at: CGPoint(x: label + CGFloat(index) * cell, y: 14)) }
        for (line, harness) in harnesses.enumerated() {
            let top = CGFloat(line + 1) * row
            text(harness.name, at: CGPoint(x: 12, y: top + 14))
            let brand = AgentBrandCatalog.brand(for: harness.id)
            for (index, side) in (tintSizes + brandSizes).enumerated() {
                let rect = CGRect(x: label + CGFloat(index) * cell + (cell - side) / 2, y: top + (row - side) / 2, width: side, height: side)
                let image: CGImage?
                if index < tintSizes.count {
                    image = brand.flatMap { TabAgentMarkCache.shared.image(brand: $0.rawValue, tint: ink, size: side, scale: scale) }
                } else {
                    image = brand.flatMap { AgentBrandCatalog.spec(for: $0)?.variant(forPointSize: Double(side)) }
                        .flatMap { AgentBrandRenderer.image($0, pixelSize: Int(side * scale), style: .brand, dark: dark) }
                }
                guard let image else {
                    text("—", at: CGPoint(x: rect.midX - 4, y: rect.midY - 7))
                    continue
                }
                // A CGImage draws upright in a y-up space: flip about the cell.
                context.saveGState()
                context.translateBy(x: 0, y: rect.minY + rect.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: rect)
                context.restoreGState()
            }
        }
        return try #require(context.makeImage())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let packageRoot = AANestedGroupsGalleryTests.packageRoot
        let out = packageRoot.appending(path: "harness-marks-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for dark in [false, true] {
            let appearance = dark ? "dark" : "light"
            // Antigravity's tab active, then inactive (Claude Code's active).
            for selected in ["agy", "claude"] {
                let name = "strip-\(selected == "agy" ? "agy-active" : "agy-inactive")-\(appearance).png"
                try AAGroupHeaderDensityGalleryTests.write(try Self.strip(dark: dark, selected: selected), to: out.appending(path: name))
            }
            try AAGroupHeaderDensityGalleryTests.write(try Self.sheet(dark: dark), to: out.appending(path: "sheet-\(appearance).png"))
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = packageRoot
        tar.arguments = ["cf", "harness-marks-gallery.tar", "harness-marks-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
