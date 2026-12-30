public import AppKit

/// The sidebar toggle's drawn glyphs (`SidebarToggleIcon` in CmuxNextApp picks one): template images
/// drawn at the toolbar icon size with the stroke weight of a regular SF Symbol at that size, so they
/// sit beside the traffic lights like the system's toolbar icons. Each has a sidebar-shown and a
/// sidebar-hidden form; `panel` also draws every step between them, so its bar slides.
public nonisolated enum SidebarToggleGlyph: String, Sendable, CaseIterable {
    case panel, railFilled, railOnly, chevronPanel, twoColumn, listRail, thickEdge

    /// The prefix of the names `TitlebarBandButton.symbol` takes for these glyphs.
    public static let prefix = "cmux.sidebarToggle."
    private static let slideSteps = 48

    /// The glyph's name for the sidebar's state.
    public func name(sidebarHidden hidden: Bool) -> String {
        Self.prefix + rawValue + (hidden ? ".hidden" : ".shown")
    }

    /// The `panel` glyph `progress` of the way from its sidebar-shown form (0) to its hidden form (1),
    /// in 48 steps; the ends are `name(sidebarHidden:)`'s names.
    public static func slideName(progress: Double) -> String {
        let step = Int((min(max(progress, 0), 1) * Double(slideSteps)).rounded())
        if step == 0 { return panel.name(sidebarHidden: false) }
        if step == slideSteps { return panel.name(sidebarHidden: true) }
        return prefix + panel.rawValue + ".\(step)"
    }

    /// A template image for a `prefix` name at `pointSize`, or nil for any other name (an SF Symbol).
    public static func image(named name: String, pointSize: CGFloat) -> NSImage? {
        guard name.hasPrefix(prefix) else { return nil }
        let parts = name.dropFirst(prefix.count).split(separator: ".")
        guard parts.count == 2, let glyph = SidebarToggleGlyph(rawValue: String(parts[0])) else { return nil }
        let hidden = parts[1] == "hidden"
        // A slide frame names its step (`slideName(progress:)`).
        let progress = Int(parts[1]).map { Double($0) / Double(slideSteps) } ?? (hidden ? 1 : 0)
        // The box of a regular SF Symbol panel glyph at this point size.
        let size = NSSize(width: (pointSize * 1.38).rounded(), height: (pointSize * 1.1).rounded())
        let image = NSImage(size: size, flipped: true) { rect in
            glyph.draw(hidden: hidden, progress: progress, in: rect, pointSize: pointSize)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Draws the glyph in black (the template's mask), y down.
    func draw(hidden: Bool, progress: Double, in canvas: CGRect, pointSize: CGFloat) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // A regular SF Symbol's stroke at toolbar sizes (about 1.1 pt at 13 pt).
        let line = max(1, pointSize * 0.085)
        let outer = canvas.insetBy(dx: line / 2 + pointSize * 0.03, dy: line / 2 + pointSize * 0.03)
        guard outer.width > 0, outer.height > 0 else { return }
        let radius = outer.height * 0.22
        let railWidth = (outer.width * 0.34).rounded()
        let dividerX = outer.minX + railWidth

        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setStrokeColor(CGColor.black)
        ctx.setFillColor(CGColor.black)
        ctx.setLineWidth(line)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        func addRoundedRect(_ rect: CGRect, radius: CGFloat) {
            guard rect.width > 0, rect.height > 0 else { return }
            let clamped = max(0, min(radius, min(rect.width, rect.height) / 2))
            if clamped > 0 {
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil))
            } else {
                ctx.addRect(rect)
            }
        }
        func strokeRoundedRect(_ rect: CGRect, radius: CGFloat) {
            addRoundedRect(rect, radius: radius)
            ctx.strokePath()
        }
        func fillRoundedRect(_ rect: CGRect, radius: CGFloat) {
            addRoundedRect(rect, radius: radius)
            ctx.fillPath()
        }
        func outline() { strokeRoundedRect(outer, radius: radius) }
        func divider() {
            ctx.move(to: CGPoint(x: dividerX, y: outer.minY))
            ctx.addLine(to: CGPoint(x: dividerX, y: outer.maxY))
            ctx.strokePath()
        }

        switch self {
        case .panel:
            outline()
            // Shown: the divider a third in, touching the frame. Hidden: a bar half the height, close to the left edge.
            let t = CGFloat(progress)
            let x = dividerX + (outer.minX + line * 2.5 - dividerX) * t
            let inset = outer.height * 0.27 * t
            ctx.move(to: CGPoint(x: x, y: outer.minY + inset))
            ctx.addLine(to: CGPoint(x: x, y: outer.maxY - inset))
            ctx.strokePath()
        case .railFilled:
            outline()
            if hidden {
                divider()
            } else {
                let rail = CGRect(x: outer.minX + line * 1.5, y: outer.minY + line * 1.5,
                                  width: railWidth - line * 2, height: outer.height - line * 3)
                fillRoundedRect(rail, radius: radius * 0.55)
            }
        case .railOnly:
            let width = (canvas.width * 0.3).rounded()
            let bar = CGRect(x: canvas.minX + canvas.width * 0.18, y: outer.minY, width: width, height: outer.height)
            if hidden { strokeRoundedRect(bar, radius: width * 0.42) } else { fillRoundedRect(bar, radius: width * 0.42) }
            // A short stub for the content beside it, so the bar reads as a rail.
            let x = bar.maxX + line * 2.2
            ctx.move(to: CGPoint(x: x, y: outer.minY + outer.height * 0.3))
            ctx.addLine(to: CGPoint(x: outer.maxX - line, y: outer.minY + outer.height * 0.3))
            ctx.move(to: CGPoint(x: x, y: outer.minY + outer.height * 0.7))
            ctx.addLine(to: CGPoint(x: outer.maxX - line * 3, y: outer.minY + outer.height * 0.7))
            ctx.strokePath()
        case .chevronPanel:
            outline()
            divider()
            let content = CGRect(x: dividerX, y: outer.minY, width: outer.maxX - dividerX, height: outer.height)
            let half = outer.height * 0.2
            let tipX = content.midX + (hidden ? half / 2 : -half / 2)
            let backX = content.midX + (hidden ? -half / 2 : half / 2)
            ctx.move(to: CGPoint(x: backX, y: content.midY - half))
            ctx.addLine(to: CGPoint(x: tipX, y: content.midY))
            ctx.addLine(to: CGPoint(x: backX, y: content.midY + half))
            ctx.strokePath()
        case .twoColumn:
            let gap = line * 1.8
            let left = CGRect(x: outer.minX, y: outer.minY, width: railWidth - gap / 2, height: outer.height)
            let right = CGRect(x: outer.minX + railWidth + gap / 2, y: outer.minY,
                               width: outer.maxX - outer.minX - railWidth - gap / 2, height: outer.height)
            let small = radius * 0.8
            if hidden { strokeRoundedRect(left, radius: small) } else { fillRoundedRect(left, radius: small) }
            strokeRoundedRect(right, radius: small)
        case .listRail:
            outline()
            divider()
            for fraction: CGFloat in [0.3, 0.5, 0.7] {
                let y = outer.minY + outer.height * fraction
                ctx.move(to: CGPoint(x: outer.minX + line * 2.2, y: y))
                ctx.addLine(to: CGPoint(x: dividerX - line * 2.2, y: y))
            }
            if hidden { ctx.setAlpha(0.4) }
            ctx.strokePath()
        case .thickEdge:
            outline()
            if hidden {
                let x = outer.minX + outer.width * 0.2
                ctx.move(to: CGPoint(x: x, y: outer.minY))
                ctx.addLine(to: CGPoint(x: x, y: outer.maxY))
                ctx.strokePath()
            } else {
                let bar = CGRect(x: outer.minX, y: outer.minY, width: outer.width * 0.2, height: outer.height)
                ctx.saveGState()
                addRoundedRect(outer, radius: radius)
                ctx.clip()
                ctx.fill(bar)
                ctx.restoreGState()
            }
        }
    }
}
