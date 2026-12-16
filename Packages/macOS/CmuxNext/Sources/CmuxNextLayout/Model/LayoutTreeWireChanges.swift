nonisolated struct LayoutTreeWireHandleRequest: Encodable {
    var handle: String
}

nonisolated struct LayoutTreeWirePaneChange: Decodable {
    var pane: PaneID
    var rect: LayoutTreeWireRect
}

nonisolated struct LayoutTreeWireDivider: Decodable {
    var id: SplitID
    var axis: SplitAxis
    var frame: LayoutTreeWireRect
    var hitFrame: LayoutTreeWireRect
    var container: LayoutTreeWireRect
    var minimumA: Double
    var minimumB: Double

    private enum CodingKeys: String, CodingKey {
        case id, axis, frame
        case hitFrame = "hit_frame"
        case container
        case minimumA = "minimum_a"
        case minimumB = "minimum_b"
    }

    var geometry: DividerGeometry {
        DividerGeometry(id: id, axis: axis, frame: frame.cgRect, hitFrame: hitFrame.cgRect,
                        container: container.cgRect, minimumA: minimumA, minimumB: minimumB)
    }
}
