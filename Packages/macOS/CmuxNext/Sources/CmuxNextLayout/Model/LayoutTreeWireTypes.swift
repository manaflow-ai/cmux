import CoreGraphics

/// The rectangle used by `cmux_layout_reducer`'s incremental split-tree wire.
nonisolated struct LayoutTreeWireRect: Codable, Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    init(_ rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        w = rect.size.width
        h = rect.size.height
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}

nonisolated struct LayoutTreeWireSize: Codable, Equatable {
    var width: Double
    var height: Double
}

nonisolated struct LayoutTreeWireStyle: Codable, Equatable {
    var minimumPane: LayoutTreeWireSize
    var dividerThickness: Double
    var dividerHitThickness: Double
    var scale: Double

    init(style: LayoutStyle, scale: CGFloat) {
        minimumPane = LayoutTreeWireSize(width: style.minimumPaneSize.width, height: style.minimumPaneSize.height)
        dividerThickness = style.dividerThickness
        dividerHitThickness = style.effectiveDividerHitThickness
        self.scale = scale
    }
}
