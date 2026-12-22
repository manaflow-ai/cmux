import CmuxMetalListCore
import CoreGraphics

// The host pictures a frame draws, resolved on the main thread for a frame the render queue builds
// (`rendersOffMain`): the host's image cache, its provider and its symbol rasterizer are the main thread's (the Mac
// sidebar's provider reads its own cache and, for a picture both caches dropped, lays its rows out again), so the
// queue never calls into the host.
extension ListSurface {
    /// Every host image and symbol `frame` draws, marked used in the host cache for this frame (as a frame built on the
    /// main thread marks them), images made by the provider when the cache dropped them.
    func pictures(for frame: ListFrame) -> ListFramePictures {
        let atlas = renderer.atlas
        atlas.beginFrame()
        var pictures = ListFramePictures()
        func add(_ item: ListDrawItem) {
            switch item.kind {
            case .image:
                guard let key = item.imageKey, pictures.images[key] == nil, let host = atlas.hostImage(key) else { return }
                pictures.images[key] = host
            case .symbol:
                guard let symbol = item.symbol, pictures.symbols[symbol] == nil,
                      let image = atlas.symbolImage(symbol, scale: scale) else { return }
                pictures.symbols[symbol] = image
            default:
                return
            }
        }
        for row in frame.rows {
            for item in row.under { add(item) }
            for fading in row.fadingOut where fading.display.items.indices.contains(fading.item) {
                add(fading.display.items[fading.item])
            }
            for item in row.display.items {
                if item.tag != .none, row.hidden.contains(item.tag) { continue }
                add(item)
            }
        }
        return pictures
    }
}
