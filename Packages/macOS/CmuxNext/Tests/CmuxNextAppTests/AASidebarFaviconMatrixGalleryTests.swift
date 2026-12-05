import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// Stills for Lawrence 2026-12-04 1:12 AM ("browser tab logo thing here does not look good ... take a bunch of
/// screenshots, with like every combination you can think of"): the real sidebar list (`SidebarListView`, its
/// `WorkspaceRowView`s and the Pinned band's `SidebarItemRowView`s) with every favicon kind in every row state.
///
/// Rows: a pinned workspace with a favicon and one without, then a colorful wide favicon (Gmail's M; long title,
/// selected), the same favicon with a short title, a dark mono mark (GitHub; hovered), a white-ground tile (busy
/// spinner), a white mono mark on transparent (unread dot), a colorful disc with a transparent margin (needs you), a
/// page with no favicon (unread count), a page whose favicon is still loading (it draws the same page placeholder until
/// the favicon arrives), and two text-only rows (one busy).
/// Columns: a narrow (200 pt) and a wide (300 pt) sidebar at each `sidebar.textSize`, at the Default interface density
/// (`DensityPreset.cozy`) and the default sidebar density.
///
/// Written under `favicon-matrix-gallery/`: `matrix-dark.png`, `matrix-light.png`, `densities-dark.png` and
/// `densities-light.png` (Compact, Default, Spacious at 260 pt), and `screenshot-rows.png` (the four rows of the
/// screenshot at Default, dark, 270 pt), bundled to `favicon-matrix-gallery.tar`. Run at a commit before the fix and
/// one after it to compare.
@MainActor @Suite(.serialized, .closesItsWindows) struct AASidebarFaviconMatrixGalleryTests {
    // MARK: Favicons (64 px, drawn here so the shots need no network)

    static func canvas(_ body: (CGContext) -> Void) -> CGImage {
        let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        body(ctx)
        return ctx.makeImage()!
    }

    /// Gmail's M: four colored strokes, wider than tall, edge to edge.
    static let gmail: CGImage = canvas { ctx in
        ctx.setLineWidth(11)
        ctx.setLineCap(.butt)
        ctx.setLineJoin(.miter)
        func stroke(_ color: CGColor, _ points: [CGPoint]) {
            ctx.setStrokeColor(color)
            ctx.addLines(between: points)
            ctx.strokePath()
        }
        stroke(CGColor(red: 0.26, green: 0.52, blue: 0.96, alpha: 1), [CGPoint(x: 5.5, y: 10), CGPoint(x: 5.5, y: 50)])
        stroke(CGColor(red: 0.2, green: 0.66, blue: 0.33, alpha: 1), [CGPoint(x: 58.5, y: 10), CGPoint(x: 58.5, y: 50)])
        stroke(CGColor(red: 0.92, green: 0.26, blue: 0.21, alpha: 1), [CGPoint(x: 5.5, y: 50), CGPoint(x: 32, y: 28), CGPoint(x: 58.5, y: 50)])
        ctx.setFillColor(CGColor(red: 0.98, green: 0.74, blue: 0.02, alpha: 1))
        ctx.fill(CGRect(x: 53, y: 48, width: 11, height: 8))
    }

    /// A favicon on its own white tile, full bleed (Notion's, Wikipedia's).
    static let whiteTile: CGImage = canvas { ctx in
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 64, height: 64), cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.fillPath()
        ctx.setFillColor(CGColor(gray: 0.05, alpha: 1))
        ctx.fill(CGRect(x: 18, y: 14, width: 8, height: 36))
        ctx.fill(CGRect(x: 38, y: 14, width: 8, height: 36))
        ctx.move(to: CGPoint(x: 18, y: 50)); ctx.addLine(to: CGPoint(x: 26, y: 50)); ctx.addLine(to: CGPoint(x: 46, y: 14))
        ctx.addLine(to: CGPoint(x: 38, y: 14)); ctx.closePath(); ctx.fillPath()
    }

    /// A colorful disc inside a transparent margin (an app-style icon).
    static let marginDisc: CGImage = canvas { ctx in
        let colors = [CGColor(red: 0.92, green: 0.26, blue: 0.21, alpha: 1), CGColor(red: 0.2, green: 0.66, blue: 0.33, alpha: 1),
                      CGColor(red: 0.26, green: 0.52, blue: 0.96, alpha: 1), CGColor(red: 0.98, green: 0.74, blue: 0.02, alpha: 1)]
        for (index, color) in colors.enumerated() {
            ctx.setFillColor(color)
            ctx.move(to: CGPoint(x: 32, y: 32))
            ctx.addArc(center: CGPoint(x: 32, y: 32), radius: 24, startAngle: CGFloat(index) * .pi / 2,
                       endAngle: CGFloat(index + 1) * .pi / 2, clockwise: false)
            ctx.closePath()
            ctx.fillPath()
        }
    }

    // MARK: The sidebar

    static let pinFavicon = LayoutItem(id: LayoutItemID("itm_matrix_pin_favicon"), ref: .workspace("local:ws-matrix-pin-favicon"))
    static let pinPlain = LayoutItem(id: LayoutItemID("itm_matrix_pin_plain"), ref: .workspace("local:ws-matrix-pin-plain"))
    static let selected = WorkspaceID("ws-matrix-gmail-long"), hovered = WorkspaceID("ws-matrix-github")

    /// The list rows, top to bottom.
    static var rows: [SidebarWorkspace] {
        func favicon(_ image: CGImage) -> WorkspaceIcon { .favicon(SidebarFavicon(image)) }
        func row(_ id: String, _ title: String, _ icon: WorkspaceIcon?, unread: UnreadState = .none,
                 activity: StatusIndicatorState = .idle) -> SidebarWorkspace {
            SidebarWorkspace(id: WorkspaceID(id), title: title, agentWorking: activity != .idle, icon: icon,
                             kind: icon == nil ? .terminal : .browser, unread: unread, activity: activity)
        }
        return [
            row(selected.rawValue, "Login for Linear - sample team workspace", favicon(gmail)),
            row("ws-matrix-gmail-short", "Inbox", favicon(gmail)),
            row(hovered.rawValue, "example/widgets pull requests", favicon(SidebarFaviconLegibilityTests.monoMark(white: false))),
            row("ws-matrix-tile", "Roadmap", favicon(whiteTile), activity: .working),
            row("ws-matrix-white", "Deploy preview", favicon(SidebarFaviconLegibilityTests.monoMark(white: true)), unread: .dot),
            row("ws-matrix-disc", "Google Search results for favicon sizes", favicon(marginDisc), activity: .waiting),
            row("ws-matrix-missing", "example.com (no favicon)", .pagePlaceholder, unread: .count(3)),
            row("ws-matrix-loading", "Loading…", .pagePlaceholder),
            row("ws-matrix-busy", "Cmd+Enter steers queued messages", nil, activity: .working),
            row("ws-matrix-plain", "Sidebar: user", nil),
        ]
    }

    /// The real list at `width`: the Pinned band (a favicon row and a text-only row), then ``rows``.
    static func list(width: CGFloat, rows: [SidebarWorkspace], pins: Bool) -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let pinned = SidebarLayoutDocument.pinnedSection(items: pins ? [pinFavicon, pinPlain] : [])
        var favicon = SidebarItemInfo(title: "Multi-tenant bash interpreter for cmux", symbol: "globe")
        favicon.favicon = SidebarFavicon(gmail)
        favicon.leadingPin = true
        favicon.workspace = WorkspaceID("ws-matrix-pin-favicon")
        var plain = SidebarItemInfo(title: "Multi-tenant bash interpreter for c", symbol: "textformat")
        plain.textOnly = true
        plain.leadingPin = true
        plain.workspace = WorkspaceID("ws-matrix-pin-plain")
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: pinned.id.rawValue)), nodes: []),
            SidebarSection(kind: .machine(machine), nodes: rows.map { .workspace($0) }),
        ], activeWorkspaceID: selected)
        let list = SidebarListView(model: model)
        var metrics = SidebarRegionMetrics.standard
        metrics.trailingTrim = SidebarStyle.rowTrailingTrim
        list.blocks = SidebarListBlocks(sections: [pinned.id.rawValue: pinned], infos: [pinFavicon.id: favicon, pinPlain.id: plain],
                                        collapsed: [], look: .quiet, metrics: metrics, drawsLines: false, appHeights: [:])
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 900))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        window.orderFrontRegardless()
        return (list, window)
    }

    /// One cell: the list at `width` in the current density and text size, `dark` or light, the hovered row hovered,
    /// cropped to its rows.
    static func cell(width: CGFloat, dark: Bool, rows: [SidebarWorkspace] = rows, pins: Bool = true) throws -> CGImage {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let (list, window) = list(width: width, rows: rows, pins: pins)
        defer { window.close() }
        let root = try #require(window.contentView)
        try AAPinnedNoCloseGalleryTests.theme(root, window, dark: dark)
        root.layer?.backgroundColor = root.performWithTheme { Palette.sidebarBackground.withAlphaComponent(1) }.cgColor
        PointerHover.setDebugPointer(nil, in: window)
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        list.setWindowVisible(true)
        list.rowViews.values.forEach { $0.needsLayout = true; $0.layoutSubtreeIfNeeded() }
        for region in list.blockRegions { region.itemViews.values.forEach { $0.layoutSubtreeIfNeeded(); $0.layout() } }
        if let row = list.rowViews[.workspace(hovered)] {
            list.setHovered(.workspace(hovered))
            row.isHovered = true
            row.needsLayout = true
            row.layoutSubtreeIfNeeded()
        }
        var area = NSRect.null
        for view in Array(list.rowViews.values) + list.blockRegions.flatMap({ Array($0.itemViews.values) }) {
            area = area.union(root.convert(view.bounds, from: view))
        }
        area.origin.x = 0
        area.size.width = width
        return try AAPinnedNoCloseGalleryTests.crop(root, area)
    }

    // MARK: Sheets

    /// `columns` of captioned images side by side on a grey sheet, one caption above each, at the images' scale.
    static func sheet(title: String, _ columns: [(String, CGImage)]) throws -> CGImage {
        let scale = 2, gap = 16 * scale, caption = 22 * scale, header = 30 * scale
        let width = columns.reduce(gap) { $0 + $1.1.width + gap }
        let height = header + caption + (columns.map(\.1.height).max() ?? 0) + gap
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        func text(_ string: String, size: CGFloat, at point: CGPoint) {
            NSAttributedString(string: string, attributes: [.font: NSFont.systemFont(ofSize: size * CGFloat(scale), weight: .semibold),
                                                            .foregroundColor: NSColor.white]).draw(at: point)
        }
        text(title, size: 15, at: CGPoint(x: gap, y: height - header + 6 * scale))
        var x = gap
        for (label, image) in columns {
            text(label, size: 11, at: CGPoint(x: x, y: height - header - caption + 5 * scale))
            ctx.draw(image, in: CGRect(x: x, y: height - header - caption - image.height, width: image.width, height: image.height))
            x += image.width + gap
        }
        NSGraphicsContext.restoreGraphicsState()
        return try #require(ctx.makeImage())
    }

    static func at<T>(_ preset: DensityPreset, _ textSize: SidebarTextSize, _ body: () throws -> T) throws -> T {
        try DensityTokens.$scoped.withValue(preset.tokens) {
            var out: T?
            try SidebarGroupRailAlignmentTests.with(.compact, .off, textSize: textSize) { out = try body() }
            return try #require(out)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "favicon-matrix-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let head = ProcessInfo.processInfo.environment["CMUX_GALLERY_LABEL"] ?? "this build"
        for dark in [true, false] {
            let look = dark ? "dark" : "light"
            var columns: [(String, CGImage)] = []
            for textSize in SidebarTextSize.allCases {
                for width in [CGFloat(200), 300] {
                    columns.append(("\(Int(width)) pt · text \(textSize.rawValue)",
                                    try Self.at(.cozy, textSize) { try Self.cell(width: width, dark: dark) }))
                }
            }
            try AAGroupHeaderDensityGalleryTests.write(try Self.sheet(title: "Favicon rows, Default density, \(look) · \(head)", columns),
                                                       to: out.appending(path: "matrix-\(look).png"))
            let densities = try [DensityPreset.compact, .cozy, .spacious].map { preset in
                ("\(preset.rawValue) · 260 pt", try Self.at(preset, .standard) { try Self.cell(width: 260, dark: dark) })
            }
            try AAGroupHeaderDensityGalleryTests.write(try Self.sheet(title: "Favicon rows by density, \(look) · \(head)", densities),
                                                       to: out.appending(path: "densities-\(look).png"))
        }
        // The screenshot's rows: the Pinned band (a favicon pin, a text-only pin), the Gmail row (selected), a busy text-only
        // row with its spinner and an idle text-only row.
        let screenshot = try Self.at(.cozy, .standard) {
            let rows = Self.rows
            return try Self.cell(width: 270, dark: true, rows: [rows[0], rows[8], rows[9]], pins: true)
        }
        try AAGroupHeaderDensityGalleryTests.write(try Self.sheet(title: "The screenshot's rows · \(head)", [("Default · 270 pt · dark", screenshot)]),
                                                   to: out.appending(path: "screenshot-rows.png"))
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "favicon-matrix-gallery.tar", "favicon-matrix-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
