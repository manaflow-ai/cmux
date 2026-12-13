import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Lawrence 2026-12-04 1:12 AM (screenshot of the sidebar: "browser tab logo thing here does not look good"): a Gmail
/// row's favicon, an M wider than tall, drew 19.5 pt wide and 15 pt tall at Default, past its 16.5 pt icon column and
/// 2 pt from its title, where a pinned row's pin above it left the full 7 pt gap. Favicons were fitted by the rule the
/// pack glyphs use (`SidebarOpticalGlyph`: the ink's height, a wide ink up to 1.25 times the square), so a wide favicon
/// grew a quarter past its square into the title's gap.
///
/// The contract: a favicon is a picture, not a line glyph. Its ink fits inside the one leading icon column (never into
/// the gap), every favicon shape fills one size along its larger side, and a pinned row's favicon is the size its
/// list row's is, at every interface density, sidebar density and text size.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarFaviconFitsItsColumnTests {
    nonisolated struct Case: CustomTestStringConvertible, Sendable {
        var preset: DensityPreset
        var density: SidebarDensity
        var textSize: SidebarTextSize
        var scale: CGFloat
        var testDescription: String {
            "\(preset.rawValue)/\(density.rawValue)/text-\(textSize.rawValue)/\(Int(scale))x"
        }
    }

    nonisolated static let cases: [Case] = DensityPreset.allCases.flatMap { preset in
        [SidebarDensity.compact, .comfortable].flatMap { density in
            SidebarTextSize.allCases.flatMap { textSize in
                [CGFloat(1), 2].map { scale in
                    Case(preset: preset, density: density, textSize: textSize, scale: scale)
                }
            }
        }
    }

    /// One point of tolerance covers the frame's size snap (`SidebarOpticalGlyph` snaps the origin and the size).
    static let tolerance: CGFloat = 1

    /// The favicon shapes a sidebar meets, drawn at 64 px.
    enum Shape: String, CaseIterable {
        /// Gmail's M: a full-width mark 4 wide for 3 high (the screenshot's row).
        case wide
        /// GitHub's disc, full bleed.
        case square
        /// A narrow, tall mark (a bookmark, an exclamation).
        case tall
        /// An app-style icon with a transparent margin inside its square.
        case margined
    }

    static func image(_ shape: Shape) -> CGImage {
        let pixels = 64
        let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let colours = [CGColor(red: 0.92, green: 0.26, blue: 0.21, alpha: 1), CGColor(red: 0.2, green: 0.66, blue: 0.33, alpha: 1),
                       CGColor(red: 0.26, green: 0.52, blue: 0.96, alpha: 1), CGColor(red: 0.98, green: 0.74, blue: 0.02, alpha: 1)]
        switch shape {
        case .wide:
            for (index, colour) in colours.enumerated() {
                ctx.setFillColor(colour)
                ctx.fill(CGRect(x: CGFloat(index) * 16, y: 8, width: 16, height: 48))
            }
        case .square:
            ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: 0, y: 0, width: 64, height: 64))
        case .tall:
            ctx.setFillColor(colours[2])
            ctx.fill(CGRect(x: 22, y: 0, width: 20, height: 64))
        case .margined:
            ctx.setFillColor(colours[0])
            ctx.fill(CGRect(x: 10, y: 10, width: 44, height: 44))
        }
        return ctx.makeImage()!
    }

    static let favicons: [Shape: SidebarFavicon] = Dictionary(uniqueKeysWithValues: Shape.allCases.map { ($0, SidebarFavicon(image($0))) })
    static func id(_ shape: Shape) -> WorkspaceID { WorkspaceID("ws-fit-\(shape.rawValue)") }
    static let plain = WorkspaceID("ws-fit-plain")
    static let pinned = LayoutItem(id: LayoutItemID("itm_fit_pin"), ref: .workspace("local:ws-fit-pinned"))

    /// The sidebar of Lawrence's screenshot: a pinned workspace (with the wide favicon), then a row per favicon shape
    /// and a text-only row.
    static func list(scale: CGFloat) -> (SidebarListView, NSWindow) {
        _ = NSApplication.shared
        let pins = SidebarLayoutDocument.pinnedSection(items: [pinned])
        var pinInfo = SidebarItemInfo(title: "Multi-tenant bash interpreter", symbol: "globe")
        pinInfo.favicon = favicons[.wide]
        pinInfo.leadingPin = true
        pinInfo.workspace = WorkspaceID("ws-fit-pinned")
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: pins.id.rawValue)), nodes: []),
            SidebarSection(kind: .machine(machine), nodes: Shape.allCases.map {
                .workspace(SidebarWorkspace(id: id($0), title: "Login for Linear", icon: .favicon(favicons[$0]!)))
            } + [.workspace(SidebarWorkspace(id: plain, title: "Cmd+Enter steers queued messages"))]),
        ])
        let list = SidebarListView(model: model)
        var metrics = SidebarRegionMetrics.standard
        metrics.trailingTrim = SidebarStyle.rowTrailingTrim
        list.blocks = SidebarListBlocks(sections: [pins.id.rawValue: pins], infos: [pinned.id: pinInfo], collapsed: [],
                                        look: .quiet, metrics: metrics, drawsLines: false, appHeights: [:])
        let window = PinnedRowsShareHomeColumnTests.ScaledWindow(
            contentRect: NSRect(x: 100, y: 100, width: 260, height: 600), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.testScale = scale
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        window.contentView = root
        list.frame = root.bounds
        root.addSubview(list)
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()
        list.rowViews.values.forEach { $0.needsLayout = true; $0.layoutSubtreeIfNeeded() }
        for region in list.blockRegions { region.itemViews.values.forEach { $0.layoutSubtreeIfNeeded(); $0.layout() } }
        return (list, window)
    }

    /// The drawn ink of a workspace row's favicon, in the row's coordinates (x and size; y is not used).
    static func ink(_ row: WorkspaceRowView, _ shape: Shape) throws -> CGRect {
        let imageView = try #require(row.icon.subviews.compactMap { $0 as? NSImageView }.first { !$0.isHidden && $0.image != nil },
                                     "\(shape.rawValue): the row drew no favicon")
        let image = try #require(imageView.image)
        let ink = try #require(SidebarGlyphInk.shared.box(of: image, glyph: "fit-test|\(shape.rawValue)|\(ObjectIdentifier(image).hashValue)"))
        let drawn = SidebarItemRowView.drawnInk(ink, image: image, in: imageView.frame)
        let minX = row.convert(NSPoint(x: drawn.minX, y: 0), from: row.icon).x
        return CGRect(x: minX, y: 0, width: drawn.width, height: drawn.height)
    }

    static func at(_ c: Case, _ body: () throws -> Void) rethrows {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let key = SidebarFaviconStyle.tunable.key
        let previous = TunableStore.shared.override(key)
        TunableStore.shared.set(key, SidebarFaviconStyle.adaptive.tunableValue)
        defer { TunableStore.shared.set(key, previous) }
        try DensityTokens.$scoped.withValue(c.preset.tokens) {
            try SidebarGroupRailAlignmentTests.with(c.density, .off, textSize: c.textSize, body)
        }
    }

    /// Every favicon shape's ink stays inside the icon column (it never reaches the gap before the title), and stands
    /// no taller than the column.
    @Test(arguments: cases)
    func aFaviconStaysInsideItsIconColumn(_ c: Case) throws {
        try Self.at(c) {
            let (list, window) = Self.list(scale: c.scale)
            defer { window.close() }
            for shape in Shape.allCases {
                let row = try HomePinnedRowAlignmentTests.row(list, Self.id(shape))
                let ink = try Self.ink(row, shape)
                let column = row.icon.frame
                #expect(ink.minX >= column.minX - Self.tolerance && ink.maxX <= column.maxX + Self.tolerance,
                        "\(c.testDescription): the \(shape.rawValue) favicon's ink spans \(ink.minX)...\(ink.maxX), its column \(column.minX)...\(column.maxX)")
                #expect(ink.height <= column.height + Self.tolerance,
                        "\(c.testDescription): the \(shape.rawValue) favicon stands \(ink.height) pt in a \(column.height) pt column")
                let gap = row.title.frame.minX - ink.maxX
                #expect(gap >= SidebarStyle.columns(rowWidth: 0).gap - Self.tolerance,
                        "\(c.testDescription): the \(shape.rawValue) favicon ends \(gap) pt before its title")
            }
        }
    }

    /// Every favicon shape fills one size along its larger side: a wide M is as wide as a disc is across, a tall mark as
    /// tall, so no favicon reads larger than its neighbors.
    @Test(arguments: cases)
    func everyFaviconShapeFillsOneSize(_ c: Case) throws {
        try Self.at(c) {
            let (list, window) = Self.list(scale: c.scale)
            defer { window.close() }
            let sides = try Shape.allCases.map { shape -> (Shape, CGFloat) in
                let ink = try Self.ink(try HomePinnedRowAlignmentTests.row(list, Self.id(shape)), shape)
                return (shape, max(ink.width, ink.height))
            }
            let square = try #require(sides.first { $0.0 == .square }?.1)
            for (shape, side) in sides {
                #expect(abs(side - square) <= Self.tolerance,
                        "\(c.testDescription): the \(shape.rawValue) favicon's larger side is \(side), the disc's \(square)")
            }
        }
    }

    /// A pinned workspace's favicon (after its pin) is the size its list row draws, inside its own column, a full gap
    /// before its title; and its title starts where an unpinned favicon row's title does, one column further in.
    @Test(arguments: cases)
    func aPinnedFaviconMatchesItsListRow(_ c: Case) throws {
        try Self.at(c) {
            let (list, window) = Self.list(scale: c.scale)
            defer { window.close() }
            let row = try HomePinnedRowAlignmentTests.row(list, Self.id(.wide))
            let listInk = try Self.ink(row, .wide)
            let item = try HomePinnedRowAlignmentTests.item(list, Self.pinned.id)
            let pinInk = try #require(item.ownIconInkFrame, "\(c.testDescription): the pinned row drew no favicon")
            #expect(abs(pinInk.width - listInk.width) <= Self.tolerance && abs(pinInk.height - listInk.height) <= Self.tolerance,
                    "\(c.testDescription): the pinned favicon is \(pinInk.size), its list row's \(listInk.size)")
            let gap = item.titleFrame.minX - pinInk.maxX
            #expect(gap >= SidebarStyle.columns(rowWidth: 0).gap - Self.tolerance,
                    "\(c.testDescription): the pinned favicon ends \(gap) pt before its title")
        }
    }
}
