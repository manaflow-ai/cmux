import AppKit
import CmuxMetalListCore
import CmuxNextDesign
import CoreText
import QuartzCore

/// Turns a row view that AppKit has configured, laid out and displayed (`SidebarMetalTemplates`) into the Metal list's
/// primitives, so the Metal list draws every row from the same code, tokens and colors as today's row views: the
/// frames are the row's own layout, the colors the ones its `updateLayer` resolved in its theme scope, the text the
/// strings, fonts and baselines its labels draw.
///
/// It walks the row's layer tree in draw order:
/// - a layer's fill and border (`backgroundColor`, `borderWidth`, `cornerRadius`, `maskedCorners`) are a rectangle;
/// - a ``ChromeLabel`` or a ``ChromeTextLayer`` is a text line (the label's 2 pt cell inset and whole-point ascender
///   baseline, the layer's pixel-rounded ascender baseline), and a horizontal gradient mask on it (the title's fade,
///   `TitleFade`) is a clip that fades out;
/// - a status indicator's turning arc is a spinner (it turns on the GPU, no frame of the row is laid out again);
/// - anything else that draws pixels of its own (an icon, a button's glyph, a badge, a shape) is drawn once by AppKit or
///   Core Animation into a bitmap and drawn as an image (`SidebarMetalImages`).
struct SidebarMetalLayerCompiler {
    /// The row view's origin in the Metal row's coordinates (the Metal list's rows span the list's whole width).
    let origin: CGPoint
    let scale: CGFloat
    let images: SidebarMetalImages
    /// Debug counters for the compile (`debug.sidebar_metal`).
    var rects = 0, texts = 0, pictures = 0, spinners = 0, dropped = 0

    init(origin: CGPoint, scale: CGFloat, images: SidebarMetalImages) {
        (self.origin, self.scale, self.images) = (origin, scale, images)
    }

    /// Draws `row` (and everything in it) into `builder`.
    mutating func compile(_ row: NSView, into builder: inout ListDisplayBuilder) {
        guard let layer = row.layer else { return }
        let frame = CGRect(origin: origin, size: row.bounds.size)
        visit(layer, row: row, frame: frame, topDown: row.isFlipped, opacity: 1, tag: nil, into: &builder)
    }

    // MARK: Walk

    private mutating func visit(_ layer: CALayer, row: NSView, frame: CGRect, topDown: Bool, opacity: CGFloat,
                                tag: ListTag?, into b: inout ListDisplayBuilder) {
        guard !layer.isHidden, layer.opacity > 0.001, frame.width > 0 || frame.height > 0 else { return }
        let view = layer.delegate as? NSView
        if let view, view !== row, view.isHidden { return }
        let alpha = opacity * CGFloat(layer.opacity)
        // A control or mark keeps its name across two layouts of the row, so the list fades it in and out as the row
        // view's own opacity change did (`ListMotion.primitive`).
        let tag = tag ?? view.flatMap(Self.tag(for:))
        if let label = view as? ChromeLabel {
            emitLabel(label, frame: frame, opacity: alpha, tag: tag, into: &b)
            return
        }
        if let text = layer as? ChromeTextLayer {
            emitText(text, frame: frame, opacity: alpha, tag: tag, into: &b)
            return
        }
        if view is StatusIndicatorView, emitSpinner(layer, frame: frame, opacity: alpha, tag: tag, into: &b) { return }
        if let field = view as? NSTextField, field !== row, !field.isEditable, field.layer?.sublayers?.isEmpty ?? true {
            emitField(field, frame: frame, opacity: alpha, tag: tag, into: &b)
            return
        }
        // A bar clipped round by its layer (a group's rail, `GroupLineView`): one rounded rectangle.
        if let bar = Self.roundedBar(layer) {
            emitFill(layer, frame: frame, topDown: topDown, opacity: alpha, tag: tag, into: &b)
            rects += 1
            b.rect(frame, fill: bar, radius: min(layer.cornerRadius, min(frame.width, frame.height) / 2),
                   corners: Self.corners(layer.maskedCorners, topDown: topDown), opacity: alpha,
                   tag: tag ?? .none, curve: Self.curve(of: layer))
            return
        }
        if Self.drawsPixels(layer) || (layer.mask != nil && Self.fade(of: layer, frame: frame) == nil) {
            emitPicture(layer, view: view, row: row, frame: frame, topDown: topDown, opacity: alpha, tag: tag, into: &b)
            // `render(in:)` draws the layer's sublayers only: the subviews whose layers AppKit has not added draw on top.
            let detached = Self.detachedSubviewLayers(of: layer)
            if !detached.isEmpty {
                visit(detached, of: layer, row: row, frame: frame, topDown: topDown, opacity: alpha, tag: tag, into: &b)
            }
            return
        }
        emitFill(layer, frame: frame, topDown: topDown, opacity: alpha, tag: tag, into: &b)
        let children = Self.children(of: layer)
        guard !children.isEmpty else { return }
        if let fade = Self.fade(of: layer, frame: frame) {
            b.clip(fade.clip, fadeTrailing: fade.trailing, fadeLeading: fade.leading) { b in
                visit(children, of: layer, row: row, frame: frame, topDown: topDown, opacity: alpha, tag: tag, into: &b)
            }
        } else if layer.masksToBounds {
            b.clip(frame) { b in
                visit(children, of: layer, row: row, frame: frame, topDown: topDown, opacity: alpha, tag: tag, into: &b)
            }
        } else {
            visit(children, of: layer, row: row, frame: frame, topDown: topDown, opacity: alpha, tag: tag, into: &b)
        }
    }

    /// `children` of `layer` (standing at `frame`), each at its own frame.
    private mutating func visit(_ children: [CALayer], of layer: CALayer, row: NSView, frame: CGRect, topDown: Bool,
                                opacity: CGFloat, tag: ListTag?, into b: inout ListDisplayBuilder) {
        for child in children {
            guard let childFrame = self.frame(of: child, in: layer, parentFrame: frame, row: row, topDown: topDown)
            else { continue }
            visit(child, row: row, frame: childFrame, topDown: Self.topDown(of: child, under: topDown), opacity: opacity,
                  tag: tag, into: &b)
        }
    }

    /// `child`'s frame in the Metal row's coordinates: a view's from AppKit's own conversion, a plain sublayer's from its
    /// frame in its parent's space, which runs top-down on screen or bottom-up (the flags of the layers above it).
    private func frame(of child: CALayer, in parent: CALayer, parentFrame: CGRect, row: NSView, topDown: Bool) -> CGRect? {
        if let view = child.delegate as? NSView, view.isDescendant(of: row) {
            let local = view.convert(view.bounds, to: row)
            return local.offsetBy(dx: origin.x, dy: origin.y)
        }
        let local = child.frame
        let bounds = parent.bounds
        let x = local.minX - bounds.minX
        let y = topDown ? local.minY - bounds.minY : bounds.height - (local.maxY - bounds.minY)
        return CGRect(x: parentFrame.minX + x, y: parentFrame.minY + y, width: local.width, height: local.height)
    }

    // MARK: Rectangles

    private mutating func emitFill(_ layer: CALayer, frame: CGRect, topDown: Bool, opacity: CGFloat, tag: ListTag?,
                                   into b: inout ListDisplayBuilder) {
        let fill = layer.backgroundColor.map(ListColor.init(cgColor:))
        let stroke = layer.borderWidth > 0 ? layer.borderColor.map { ListStroke(width: layer.borderWidth, color: ListColor(cgColor: $0)) } : nil
        guard (fill?.a ?? 0) > 0.001 || stroke != nil else { return }
        rects += 1
        b.rect(frame, fill: fill ?? .clear, radius: min(layer.cornerRadius, min(frame.width, frame.height) / 2),
               corners: Self.corners(layer.maskedCorners, topDown: topDown), stroke: stroke,
               opacity: opacity, tag: tag ?? .none, curve: Self.curve(of: layer))
    }

    /// The layer's corner curve: an unread badge's capsule and a selection's rounded fill draw continuous corners
    /// (`CALayer.cornerCurve`), which the Metal list draws as Core Animation does (`ListCornerCurve`).
    static func curve(of layer: CALayer) -> ListCornerCurve {
        layer.cornerCurve == .continuous ? .continuous : .circular
    }

    /// Core Animation names corners in the layer's own space (min Y is the bottom in an unflipped one).
    static func corners(_ mask: CACornerMask, topDown: Bool) -> ListCorners {
        var corners: ListCorners = []
        let top: (CACornerMask, CACornerMask) = topDown ? (.layerMinXMinYCorner, .layerMaxXMinYCorner)
            : (.layerMinXMaxYCorner, .layerMaxXMaxYCorner)
        let bottom: (CACornerMask, CACornerMask) = topDown ? (.layerMinXMaxYCorner, .layerMaxXMaxYCorner)
            : (.layerMinXMinYCorner, .layerMaxXMinYCorner)
        if mask.contains(top.0) { corners.insert(.topLeft) }
        if mask.contains(top.1) { corners.insert(.topRight) }
        if mask.contains(bottom.0) { corners.insert(.bottomLeft) }
        if mask.contains(bottom.1) { corners.insert(.bottomRight) }
        return corners
    }

    /// A layer that clips to its rounded bounds and shows only a shape whose path is a rectangle covering them, filled
    /// with one color (its other children hidden): the fill.
    static func roundedBar(_ layer: CALayer) -> ListColor? {
        guard layer.masksToBounds, layer.cornerRadius > 0, layer.mask == nil else { return nil }
        let shown = (layer.sublayers ?? []).filter { !$0.isHidden && $0.opacity > 0.001 }
        guard shown.count == 1, let shape = shown.first as? CAShapeLayer, shape.sublayers?.isEmpty ?? true,
              let path = shape.path, let fill = shape.fillColor, fill.alpha > 0,
              shape.strokeColor == nil || shape.lineWidth == 0 else { return nil }
        var rect = CGRect.zero
        guard path.isRect(&rect) else { return nil }
        let covered = shape.convert(rect, to: layer)
        guard covered.contains(layer.bounds.insetBy(dx: 0.01, dy: 0.01)) else { return nil }
        return ListColor(cgColor: fill)
    }

    // MARK: Spinners

    /// A status indicator whose glyph turns (`StatusIndicatorPlan` `.spin`): a spinner the GPU turns, as wide as the
    /// glyph, at the indicator's stroke, sweep, period and ink. False for any still glyph (a dot, a check): a picture.
    private mutating func emitSpinner(_ layer: CALayer, frame: CGRect, opacity: CGFloat, tag: ListTag?,
                                      into b: inout ListDisplayBuilder) -> Bool {
        guard let (turning, animation) = Self.turningLayer(in: layer) else { return false }
        let config = StatusIndicatorAppearance.shared.config
        let ink = Self.ink(in: turning) ?? Self.ink(in: layer) ?? .black
        let period = animation.duration > 0 ? animation.duration : (config.spinnerPeriod ?? 1)
        // Core Animation's angle at media time t is 2π (t - beginTime) / period: the same angle on the list's clock.
        let phase = -2 * Double.pi * (animation.beginTime / period).truncatingRemainder(dividingBy: 1)
        let side = min(frame.width, frame.height)
        let box = CGRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side)
        spinners += 1
        b.spinner(in: box, color: ink.withAlpha(ink.a * Float(opacity)), lineWidth: config.settings.thickness,
                  sweep: CGFloat(config.arcLength), period: CGFloat(period), phase: CGFloat(phase), tag: tag ?? "spinner")
        return true
    }

    /// The layer under `layer` that turns forever (the spinner's glyph) and its rotation.
    static func turningLayer(in layer: CALayer) -> (CALayer, CABasicAnimation)? {
        var pending = [layer]
        while let next = pending.popLast() {
            for key in next.animationKeys() ?? [] {
                if let spin = next.animation(forKey: key) as? CABasicAnimation, spin.keyPath?.contains("rotation") == true,
                   spin.repeatCount > 1_000 || spin.repeatDuration > 1_000 { return (next, spin) }
            }
            pending.append(contentsOf: children(of: next))
        }
        return nil
    }

    /// The first ink under `layer`: a shape's stroke or fill, else a fill.
    static func ink(in layer: CALayer) -> ListColor? {
        var pending = [layer]
        while !pending.isEmpty {
            let next = pending.removeFirst()
            if let shape = next as? CAShapeLayer, let color = shape.lineWidth > 0 ? shape.strokeColor : shape.fillColor {
                return ListColor(cgColor: color)
            }
            if let color = next.backgroundColor, color.alpha > 0 { return ListColor(cgColor: color) }
            pending.append(contentsOf: children(of: next))
        }
        return nil
    }

    // MARK: Pictures

    /// Whether `layer` draws pixels of its own that only Core Animation or AppKit can draw exactly.
    static func drawsPixels(_ layer: CALayer) -> Bool {
        layer.contents != nil || layer is CAShapeLayer || layer is CAGradientLayer || layer is CATextLayer
            || layer is CAReplicatorLayer || !(layer.filters?.isEmpty ?? true)
    }

    /// `layer` and everything under it as one picture, drawn the way it shows: a view that draws itself through
    /// `cacheDisplay` (its own drawing, upright), any other layer through `render(in:)`.
    private mutating func emitPicture(_ layer: CALayer, view: NSView?, row: NSView, frame: CGRect, topDown: Bool,
                                      opacity: CGFloat, tag: ListTag?, into b: inout ListDisplayBuilder) {
        guard let image = Self.picture(of: layer, view: view, frame: frame, topDown: topDown, scale: scale) else {
            dropped += 1
            return
        }
        for tile in tiles(of: image, at: frame.origin) {
            b.image(tile.key, in: tile.rect, opacity: opacity, tag: tag ?? .none)
        }
    }

    /// `image` (at `scale`, its top left at `origin`) as the atlas's pictures: it keeps them up to `atlasSide` pixels a
    /// side, so a larger one is tiles of that size. A tile the atlas refused is counted dropped.
    mutating func tiles(of image: CGImage, at origin: CGPoint) -> [(key: String, rect: CGRect)] {
        let side = SidebarMetalImages.atlasSide
        var tiles: [(key: String, rect: CGRect)] = []
        var y = 0
        while y < image.height {
            var x = 0
            let height = min(side, image.height - y)
            while x < image.width {
                let width = min(side, image.width - x)
                let tile = (x == 0 && y == 0 && width == image.width && height == image.height) ? image
                    : image.cropping(to: CGRect(x: x, y: y, width: width, height: height))
                if let tile, let key = images.key(for: tile) {
                    pictures += 1
                    tiles.append((key, CGRect(x: origin.x + CGFloat(x) / scale, y: origin.y + CGFloat(y) / scale,
                                              width: CGFloat(width) / scale, height: CGFloat(height) / scale)))
                } else {
                    dropped += 1
                }
                x += side
            }
            y += side
        }
        return tiles
    }

    static func picture(of layer: CALayer, view: NSView?, frame: CGRect, topDown: Bool, scale: CGFloat) -> CGImage? {
        guard let context = SidebarMetalImages.context(size: frame.size, scale: scale) else { return nil }
        context.scaleBy(x: scale, y: scale)
        // Render in the layer's own space as it shows on screen: a layer whose space runs top-down draws flipped.
        if topDown {
            context.translateBy(x: 0, y: frame.height)
            context.scaleBy(x: 1, y: -1)
        }
        let bounds = layer.bounds
        let turn = layer.affineTransform()
        if turn.isIdentity {
            context.translateBy(x: -bounds.minX, y: -bounds.minY)
        } else {
            // `render(in:)` draws a layer in its own space, without its own transform (a disclosure chevron's turn,
            // `DisclosureChevronView`): place it as its parent does, its anchor at its position, turned about it, in
            // the box its frame takes in the parent.
            let shown = layer.frame
            let anchor = CGPoint(x: bounds.minX + layer.anchorPoint.x * bounds.width,
                                 y: bounds.minY + layer.anchorPoint.y * bounds.height)
            context.translateBy(x: layer.position.x - shown.minX, y: layer.position.y - shown.minY)
            context.concatenate(turn)
            context.translateBy(x: -anchor.x, y: -anchor.y)
        }
        let opacity = layer.opacity
        layer.opacity = 1
        defer { layer.opacity = opacity }
        layer.render(in: context)
        return context.makeImage()
    }

    // MARK: Names and orientation

    /// A stable primitive name for the row's controls and marks (their fades between layouts).
    static func tag(for view: NSView) -> ListTag? {
        switch view {
        case is StatusIndicatorView: "status"
        case is UnreadBadgeView: "unread"
        case is RowBadgeView: "rowBadge"
        case let button as SidebarIconButton where button.accessibilityIdentifier().hasSuffix(".close"): "close"
        case is OverflowButton: "more"
        case is MarqueeLabel: .text("title")
        default: nil
        }
    }

    /// Whether `child`'s space runs top-down on screen, under a parent whose space does when `parentTopDown`: a view's
    /// layer runs as its view's space (AppKit flips it to match, whether or not it is in its superview's layer yet), a
    /// plain sublayer flips its parent's when its geometry is flipped.
    static func topDown(of child: CALayer, under parentTopDown: Bool) -> Bool {
        if let view = child.delegate as? NSView { return view.isFlipped }
        return parentTopDown != child.isGeometryFlipped
    }

    // MARK: Children

    /// `layer`'s children in draw order: its own sublayers (but its mask), then the layer of each of its view's subviews
    /// that AppKit has not added to them. AppKit adds a subview's layer to its superview's lazily, so a row laid out and
    /// displayed in a window can hold subviews whose layers stand alone (the title, the status indicator): the views,
    /// not `sublayers` alone, say what a view's layer shows.
    static func children(of layer: CALayer) -> [CALayer] {
        (layer.sublayers ?? []).filter { $0 !== layer.mask } + detachedSubviewLayers(of: layer)
    }

    /// The layers of `layer`'s view's subviews that are not among `layer`'s sublayers, in subview order.
    static func detachedSubviewLayers(of layer: CALayer) -> [CALayer] {
        guard let view = layer.delegate as? NSView, !view.subviews.isEmpty else { return [] }
        return view.subviews.compactMap { subview in
            guard let sublayer = subview.layer, sublayer.superlayer !== layer else { return nil }
            return sublayer
        }
    }
}
