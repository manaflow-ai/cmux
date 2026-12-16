struct LayoutTreeWireRequest: Encodable {
    var handle: String
    var root: SplitNode?
    var viewport: LayoutTreeWireRect
    var style: LayoutTreeWireStyle
}

struct LayoutTreeWireRatioRequest: Encodable {
    var handle: String
    var split: SplitID
    var ratio: Double
}

struct LayoutTreeWireResizeRequest: Encodable {
    var handle: String
    var viewport: LayoutTreeWireRect
}
