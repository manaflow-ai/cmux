import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// `Icon`: a pack icon or SF Symbol (`symbol`) at `size` points (the small icon size by default), in
/// the `color` tone (secondary by default). `symbolRendering` `hierarchical`, `palette` or
/// `multicolor` draws the system SF Symbol with that `NSImage.SymbolConfiguration` (hierarchical in
/// the tone, palette in `symbolColors` (1 to 3 tones or hex), multicolor in the symbol's own colors
/// with the tone where it has none); a name that is not a system symbol, and `monochrome`, draw as before.
final class AppSceneIconNSView: AppSceneNodeNSView {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct SymbolKey: Equatable {
        let name: String
        let mode: String
        let side: CGFloat
        let colors: [ColorKey]
    }

    private let image = NSImageView()
    private var side: CGFloat { node.number("size").map { CGFloat($0) } ?? Metrics.smallIconSize }
    /// What the drawn system symbol was made from, so a repaint or scene diff with the same inputs keeps the image.
    private var drawnSymbol: SymbolKey?
    /// What the drawn template icon was made from, so repeat scene diffs skip `NSImage.icon(symbol:size:)`.
    private var drawnTemplate: (symbol: String, side: CGFloat)?
    /// The last resolved unconfigured system symbol, shared between `configure` and `paint` to avoid double CoreUI lookups.
    private var cachedSystemSymbol: (name: String, image: NSImage)?
    private var appliedTemplateTint: ColorKey?
    var templateTintApplyCount = 0
    var symbolBuildCount = 0
    var layoutFrameApplyCount = 0
    var resolveSystemSymbol: @MainActor (String) -> NSImage? = { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    var resolveTemplateIcon: @MainActor (String, CGFloat) -> NSImage = { NSImage.icon(symbol: $0, size: $1) }

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        image.imageScaling = .scaleProportionallyDown
        addSubview(image)
    }

    /// The rendering mode that needs the system symbol, or nil for the template image.
    private var colorMode: String?

    private func systemSymbol(named name: String) -> NSImage? {
        if let cached = cachedSystemSymbol, cached.name == name { return cached.image }
        guard let resolved = resolveSystemSymbol(name) else { return nil }
        cachedSystemSymbol = (name, resolved)
        return resolved
    }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        // With an `animation`, a new symbol or color crossfades in place.
        if let motion = changeMotion, ["symbol", "color", "symbolRendering", "symbolColors"].contains(where: { previousNode?.props[$0] != node.props[$0] }) {
            Motion.appScenes.sceneCrossfade(motion, on: image.layer, in: window)
        }
        colorMode = node.string("symbolRendering").flatMap { mode in
            guard ["hierarchical", "palette", "multicolor"].contains(mode), let name = node.string("symbol"),
                  systemSymbol(named: name) != nil else { return nil }
            return mode
        }
        if colorMode == nil {
            drawnSymbol = nil
            let symbol = node.string("symbol") ?? "circle"
            let currentSide = side
            if drawnTemplate?.symbol != symbol || drawnTemplate?.side != currentSide {
                image.image = resolveTemplateIcon(symbol, currentSide)
                drawnTemplate = (symbol, currentSide)
            }
        } else {
            drawnTemplate = nil
            appliedTemplateTint = nil
        }
    }

    override func paint() {
        performWithTheme {
            let tint = node.props["color"]?.sceneColor ?? Palette.textSecondary
            guard let mode = colorMode, let name = node.string("symbol") else {
                let tintKey = ColorKey(tint)
                guard appliedTemplateTint != tintKey else { return }
                appliedTemplateTint = tintKey
                templateTintApplyCount += 1
                image.contentTintColor = tint
                return
            }
            // 1 to 3 colors, all valid, else none (the tint), as the web renderer and the builder refuse.
            let given = node.props["symbolColors"]?.arrayValue ?? []
            let parsed = given.compactMap(\.sceneColor)
            let palette = (1...3).contains(given.count) && parsed.count == given.count ? parsed : []
            let colors = mode == "palette" && !palette.isEmpty ? palette : [tint]
            appliedTemplateTint = nil
            if image.contentTintColor != nil { image.contentTintColor = nil }
            let symbolKey = SymbolKey(name: name, mode: mode, side: side, colors: colors.map(ColorKey.init))
            if drawnSymbol == symbolKey { return }
            var config = NSImage.SymbolConfiguration(pointSize: side, weight: .regular)
            switch mode {
            case "hierarchical": config = config.applying(NSImage.SymbolConfiguration(hierarchicalColor: tint))
            case "palette": config = config.applying(NSImage.SymbolConfiguration(paletteColors: colors))
            // The tone first, so a layer the symbol leaves uncolored (a cloud) takes it, not black.
            default: config = config.applying(NSImage.SymbolConfiguration(paletteColors: colors)).applying(.preferringMulticolor())
            }
            image.image = systemSymbol(named: name)?.withSymbolConfiguration(config)
            drawnSymbol = symbolKey
            symbolBuildCount += 1
        }
    }

    override var contentNaturalWidth: CGFloat? { side }
    override func contentHeight(width: CGFloat) -> CGFloat { side }
    override func layoutContent(in rect: CGRect) {
        let targetFrame = CGRect(x: rect.minX, y: rect.midY - side / 2, width: side, height: side).integral
        if image.frame != targetFrame {
            image.frame = targetFrame
            layoutFrameApplyCount += 1
        }
    }
}
