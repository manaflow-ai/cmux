nonisolated struct LayoutTreeWireRequest: Encodable {
    var handle: String
    var root: SplitNode?
    var viewport: LayoutTreeWireRect
    var style: LayoutTreeWireStyle
}

nonisolated struct LayoutTreeWireRatioRequest: Encodable {
    var handle: String
    var split: SplitID
    var ratio: Double
}

nonisolated struct LayoutTreeWireResizeRequest: Encodable {
    var handle: String
    var viewport: LayoutTreeWireRect
}
