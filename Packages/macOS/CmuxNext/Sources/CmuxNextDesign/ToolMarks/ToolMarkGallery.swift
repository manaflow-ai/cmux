public import AppKit
public import CmuxAgentBrands

/// The two built-in agent tools the composer's @ menu, `/` menu and badges show beside the chat harnesses' marks.
nonisolated public enum ToolMark: String, CaseIterable, Sendable {
    case computerUse = "computer-use"
    case browserUse = "browser-use"

    /// The tool's mark in the agent brand catalog (`design/agent-icons/svg/<id>.svg`, cmux's own art).
    public var brand: AgentBrandID { AgentBrandID(rawValue: rawValue) }

    /// The row's name, as the menus show it.
    public var title: String {
        switch self {
        case .computerUse: "Computer Use"
        case .browserUse: "Browser Use"
        }
    }

    /// The row's hint, as the menus show it (webviews `mention.computerUseHint`, `mention.browserUseHint`).
    var hint: String {
        switch self {
        case .computerUse: "Agents can use your apps when you ask them to"
        case .browserUse: "Agents can use the cmux browser when you ask them to"
        }
    }
}

/// Icon directions for Computer Use and Browser Use (Lawrence 2026-12-05 on the agent menu's two blue tiles: "come up
/// with better icons for these and show me"). Each direction changes one thing, named by ``axis``; ``current`` is the
/// shipped raster tile, drawn from the PNG the caller passes. Every other direction draws the tools' vector marks from
/// the agent brand catalog with ``AgentBrandRenderer``, the renderer the harness marks use, so each is crisp at every
/// size and scale.
nonisolated public enum ToolMarkDirection: String, CaseIterable, Sendable {
    /// The shipped 192 px tiles: a midnight square with a glowing blue glyph.
    case current
    /// The glyph alone in the cursor's blue gradient, no container: the harness marks' own form.
    case bare
    /// The glyph alone in the row's text color: the menu's line icons' form.
    case ink
    /// The tile kept, its glow and texture dropped: a flat blue rounded square with a white glyph.
    case flatTile
    /// A pale blue rounded square under a blue glyph: macOS Settings' soft icon form.
    case softChip
    /// One family: the cursor on a display (Computer Use) and on the globe (Browser Use).
    case cursorFamily

    public var title: String {
        switch self {
        case .current: "Current"
        case .bare: "Bare mark"
        case .ink: "Ink"
        case .flatTile: "Flat tile"
        case .softChip: "Soft chip"
        case .cursorFamily: "Cursor family"
        }
    }

    /// What this direction changes, in a phrase.
    public var axis: String {
        switch self {
        case .current: "raster tile, glow"
        case .bare: "no container, brand blue"
        case .ink: "no container, no color"
        case .flatTile: "vector tile, no glow"
        case .softChip: "tinted container"
        case .cursorFamily: "cursor + object"
        }
    }
}

/// Draws the directions and lays them out as a sheet (``ToolMarkGallerySheet``).
nonisolated public struct ToolMarkGallery {
    public nonisolated init() {}
    /// The cursor's blue: the middle stop of its gradient (#62D8FB, #2691FC, #3060F6).
    static let blue: UInt32 = 0x2691FC
    static let lightBlue: UInt32 = 0x62B4FF

    static func color(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255, alpha: alpha)
    }

    /// Draws `tool` in `direction` fitted in `rect` of a top-left-origin context. `ink` is the row's text color;
    /// `current` is the shipped tile (nil draws nothing for ``ToolMarkDirection/current``).
    public static func draw(_ tool: ToolMark, _ direction: ToolMarkDirection, in context: CGContext, rect: CGRect,
                            dark: Bool, ink: CGColor, current: CGImage?) {
        guard let spec = AgentBrandCatalog.spec(for: tool.brand) else { return }
        switch direction {
        case .current:
            guard let current else { return }
            context.saveGState()
            context.interpolationQuality = .high
            // A CGImage draws upright in a y-up space: flip about the rect.
            context.translateBy(x: 0, y: rect.minY + rect.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(current, in: rect)
            context.restoreGState()
        case .bare:
            AgentBrandRenderer.draw(spec, in: context, rect: rect, style: .brand, dark: dark, monoColor: ink)
        case .ink:
            AgentBrandRenderer.draw(spec, in: context, rect: rect, style: .mono, dark: dark, monoColor: ink)
        case .flatTile:
            let tile = CGPath(roundedRect: rect, cornerWidth: rect.width * 0.25, cornerHeight: rect.height * 0.25, transform: nil)
            context.saveGState()
            context.addPath(tile)
            context.clip()
            let colors = [color(0x3E8EFF), color(0x2259E6)] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
                context.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.minY), end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
            }
            context.restoreGState()
            AgentBrandRenderer.draw(spec, in: context, rect: glyphRect(tool, in: rect), style: .mono, dark: dark,
                                    monoColor: CGColor(gray: 1, alpha: 1))
        case .softChip:
            let tile = CGPath(roundedRect: rect, cornerWidth: rect.width * 0.25, cornerHeight: rect.height * 0.25, transform: nil)
            context.addPath(tile)
            context.setFillColor(color(blue, alpha: dark ? 0.24 : 0.14))
            context.fillPath()
            AgentBrandRenderer.draw(spec, in: context, rect: glyphRect(tool, in: rect), style: .mono, dark: dark,
                                    monoColor: color(dark ? lightBlue : blue))
        case .cursorFamily:
            drawFamily(tool, spec: spec, in: context, rect: rect, dark: dark)
        }
    }

    /// The glyph's place on a tile: inset so the tile keeps a margin; the cursor sits a little toward the
    /// bottom right, so its weight (the tip is light, the heel heavy) reads centered.
    static func glyphRect(_ tool: ToolMark, in rect: CGRect) -> CGRect {
        let inset = rect.insetBy(dx: rect.width * 0.22, dy: rect.height * 0.22)
        guard tool == .computerUse else { return inset }
        return inset.offsetBy(dx: rect.width * 0.03, dy: rect.height * 0.03)
    }

    /// The object (a display for Computer Use, the globe for Browser Use) in the blue, and the cursor over its
    /// bottom right with a clear ring cut around it.
    static func drawFamily(_ tool: ToolMark, spec: AgentBrandSpec, in context: CGContext, rect: CGRect, dark: Bool) {
        let ink = color(dark ? lightBlue : blue)
        let unit = rect.width / 24
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        switch tool {
        case .computerUse:
            // A display, 2 units thick on the 24 grid, and its foot.
            let screen = CGRect(x: rect.minX + 1.5 * unit, y: rect.minY + 3 * unit, width: 21 * unit, height: 14.5 * unit)
            let outer = CGPath(roundedRect: screen, cornerWidth: 3 * unit, cornerHeight: 3 * unit, transform: nil)
            let inner = CGPath(roundedRect: screen.insetBy(dx: 2 * unit, dy: 2 * unit), cornerWidth: 1.5 * unit, cornerHeight: 1.5 * unit, transform: nil)
            context.addPath(outer)
            context.addPath(inner)
            context.setFillColor(ink)
            context.fillPath(using: .evenOdd)
            context.addPath(CGPath(roundedRect: CGRect(x: rect.minX + 7.5 * unit, y: rect.minY + 19 * unit, width: 9 * unit, height: 2 * unit),
                                   cornerWidth: unit, cornerHeight: unit, transform: nil))
            context.fillPath()
        case .browserUse:
            AgentBrandRenderer.draw(spec, in: context, rect: rect.insetBy(dx: 1.5 * unit, dy: 1.5 * unit), style: .mono, dark: dark, monoColor: ink)
        }
        if let cursor = AgentBrandCatalog.spec(for: .computerUse), let d = cursor.paths.first?.d, let path = AgentBrandRenderer.path(d) {
            let box = CGRect(x: rect.minX + 11 * unit, y: rect.minY + 10 * unit, width: 13 * unit, height: 13 * unit)
            if let transform = AgentBrandRenderer.transform(for: cursor, in: box, style: .mono) {
                var place = transform
                if let placed = path.copy(using: &place) {
                    // The ring: clear the cursor's outline, 1.5 units each side (a 3-unit stroke), out of the object.
                    context.setBlendMode(.clear)
                    context.addPath(placed)
                    context.setLineWidth(3 * unit)
                    context.setLineJoin(.round)
                    context.drawPath(using: .fillStroke)
                    context.setBlendMode(.normal)
                    AgentBrandRenderer.draw(cursor, in: context, rect: box, style: .brand, dark: dark, monoColor: ink)
                }
            }
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

/// The gallery sheet: one column per direction (``ToolMarkDirection/current`` first), and rows for the agent menu
/// as it draws them (14 pt, Retina), the marks at 14 pt on a 1x screen (each pixel shown doubled), at 14 pt on
/// Retina, and at 28 pt (2x). Light or dark.
public struct ToolMarkGallerySheet {
    public var dark: Bool
    /// The shipped tiles (`webviews/src/agent-session/acpmux/icons/computerUseTile.png`, `browserUseTile.png`).
    public var current: [ToolMark: CGImage]
    /// The sheet's pixels per point.
    public var scale: CGFloat

    public init(dark: Bool, current: [ToolMark: CGImage], scale: CGFloat = 2) {
        self.dark = dark
        self.current = current
        self.scale = scale
    }

    static let labelWidth: CGFloat = 132
    static let columnWidth: CGFloat = 236
    static let headerHeight: CGFloat = 52
    static let menuRowHeight: CGFloat = 26
    static let menuIcon: CGFloat = 14
    /// The menu's neighbors: harness rows with their marks (the agent menu lists chats beside the tools).
    static let neighbors: [(brand: AgentBrandID, title: String, hint: String)] = [
        (.claude, "Claude Code", "Read-only guest"), (.antigravity, "Antigravity", "Read-only guest"),
    ]

    enum Row: CaseIterable {
        case menu, pixels1x, retina, double

        var title: String {
            switch self {
            case .menu: "Agent menu"
            case .pixels1x: "14 pt, 1x screen"
            case .retina: "14 pt, Retina"
            case .double: "28 pt (2x)"
            }
        }

        var height: CGFloat {
            switch self {
            case .menu: 12 + CGFloat(ToolMarkGallerySheet.neighbors.count + ToolMark.allCases.count) * ToolMarkGallerySheet.menuRowHeight
            case .pixels1x, .retina: 44
            case .double: 60
            }
        }
    }

    public var size: CGSize {
        CGSize(width: Self.labelWidth + CGFloat(ToolMarkDirection.allCases.count) * Self.columnWidth + 16,
               height: Self.headerHeight + Row.allCases.reduce(0) { $0 + $1.height + 12 } + 8)
    }

    /// Renders the sheet, or nil when no bitmap context can be made.
    @MainActor public func image() -> CGImage? {
        let size = size
        guard let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        let page = dark ? NSColor(white: 0.11, alpha: 1) : NSColor(white: 0.965, alpha: 1)
        context.setFillColor(page.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }
        let text = dark ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.1, alpha: 1)
        let ink = text.withAlphaComponent(0.78).cgColor
        func write(_ string: String, at point: CGPoint, size: CGFloat = 11, weight: NSFont.Weight = .regular, alpha: CGFloat = 1, width: CGFloat? = nil) {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let attributed = NSAttributedString(string: string, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: text.withAlphaComponent(alpha), .paragraphStyle: style,
            ])
            if let width {
                attributed.draw(with: CGRect(x: point.x, y: point.y, width: width, height: size * 1.4), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            } else {
                attributed.draw(at: point)
            }
        }
        for (index, direction) in ToolMarkDirection.allCases.enumerated() {
            let x = Self.labelWidth + CGFloat(index) * Self.columnWidth
            write(direction.title, at: CGPoint(x: x, y: 12), size: 13, weight: .semibold)
            write(direction.axis, at: CGPoint(x: x, y: 30), alpha: 0.55)
        }
        var top = Self.headerHeight
        for row in Row.allCases {
            write(row.title, at: CGPoint(x: 16, y: top + row.height / 2 - 8), alpha: 0.6)
            for (index, direction) in ToolMarkDirection.allCases.enumerated() {
                let cell = CGRect(x: Self.labelWidth + CGFloat(index) * Self.columnWidth, y: top, width: Self.columnWidth - 16, height: row.height)
                switch row {
                case .menu:
                    drawMenu(direction, in: context, cell: cell, ink: ink, write: write)
                case .pixels1x, .retina, .double:
                    let side: CGFloat = row == .double ? 28 : 14
                    for (place, tool) in ToolMark.allCases.enumerated() {
                        let rect = CGRect(x: cell.minX + 8 + CGFloat(place) * (side + 28), y: cell.midY - side / 2, width: side, height: side)
                        if row == .pixels1x {
                            drawPixels(tool, direction, in: context, rect: rect, ink: ink)
                        } else {
                            ToolMarkGallery.draw(tool, direction, in: context, rect: rect, dark: dark, ink: ink, current: current[tool])
                        }
                    }
                }
            }
            top += row.height + 12
        }
        return context.makeImage()
    }

    /// A popup menu as the composer's @ menu draws it: harness rows with their marks, then the two tools.
    @MainActor private func drawMenu(_ direction: ToolMarkDirection, in context: CGContext, cell: CGRect, ink: CGColor,
                          write: (String, CGPoint, CGFloat, NSFont.Weight, CGFloat, CGFloat?) -> Void) {
        let menu = cell.insetBy(dx: 0, dy: 2)
        context.addPath(CGPath(roundedRect: menu, cornerWidth: 10, cornerHeight: 10, transform: nil))
        context.setFillColor(dark ? NSColor(white: 0.19, alpha: 1).cgColor : NSColor.white.cgColor)
        context.fillPath()
        context.addPath(CGPath(roundedRect: menu.insetBy(dx: 0.25, dy: 0.25), cornerWidth: 10, cornerHeight: 10, transform: nil))
        context.setStrokeColor(CGColor(gray: dark ? 1 : 0, alpha: dark ? 0.12 : 0.1))
        context.setLineWidth(0.5)
        context.strokePath()
        var y = menu.minY + 4
        func row(title: String, hint: String, highlighted: Bool, icon: (CGRect) -> Void) {
            let rowRect = CGRect(x: menu.minX + 4, y: y, width: menu.width - 8, height: Self.menuRowHeight - 2)
            if highlighted {
                context.addPath(CGPath(roundedRect: rowRect, cornerWidth: 6, cornerHeight: 6, transform: nil))
                context.setFillColor(CGColor(gray: dark ? 1 : 0, alpha: dark ? 0.1 : 0.06))
                context.fillPath()
            }
            icon(CGRect(x: rowRect.minX + 8, y: rowRect.midY - Self.menuIcon / 2, width: Self.menuIcon, height: Self.menuIcon))
            let titleX = rowRect.minX + 8 + Self.menuIcon + 8
            write(title, CGPoint(x: titleX, y: rowRect.midY - 8.5), 13, .regular, 1, nil)
            let titleWidth = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
            write(hint, CGPoint(x: titleX + titleWidth + 6, y: rowRect.midY - 7.5), 12, .regular, 0.45, rowRect.maxX - titleX - titleWidth - 12)
            y += Self.menuRowHeight
        }
        for neighbor in Self.neighbors {
            row(title: neighbor.title, hint: neighbor.hint, highlighted: false) { rect in
                if let spec = AgentBrandCatalog.spec(for: neighbor.brand)?.variant(forPointSize: Double(rect.width)) {
                    AgentBrandRenderer.draw(spec, in: context, rect: rect, style: .brand, dark: dark, monoColor: ink)
                }
            }
        }
        for (index, tool) in ToolMark.allCases.enumerated() {
            row(title: tool.title, hint: tool.hint, highlighted: index == 0) { rect in
                ToolMarkGallery.draw(tool, direction, in: context, rect: rect, dark: dark, ink: ink, current: current[tool])
            }
        }
    }

    /// The mark rendered at 14 px, as a 1x screen shows it, drawn with each pixel doubled (no smoothing).
    @MainActor private func drawPixels(_ tool: ToolMark, _ direction: ToolMarkDirection, in context: CGContext, rect: CGRect, ink: CGColor) {
        let pixels = Int(rect.width)
        guard let bitmap = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        bitmap.translateBy(x: 0, y: CGFloat(pixels))
        bitmap.scaleBy(x: 1, y: -1)
        ToolMarkGallery.draw(tool, direction, in: bitmap, rect: CGRect(x: 0, y: 0, width: pixels, height: pixels), dark: dark, ink: ink,
                             current: current[tool])
        guard let image = bitmap.makeImage() else { return }
        context.saveGState()
        context.interpolationQuality = .none
        context.translateBy(x: 0, y: rect.minY + rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: rect)
        context.restoreGState()
    }
}
