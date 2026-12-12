import CmuxNextWakeups
import CoreGraphics
public import Foundation
import ImageIO

/// One row of a ``PaletteImageChoicePage``: a value, its title, its section, and the picture its tile shows.
public nonisolated struct PaletteImageChoice: Sendable {
    public let id: String
    public let title: String
    public let section: PaletteSection
    public let symbol: String
    /// Where the picture the tile shows is, asked off the main thread when the page opens (finding a file can read
    /// the disk); nil, or nil from it, draws `symbol`.
    public let imageURL: (@Sendable () -> URL?)?

    public init(id: String, title: String, section: PaletteSection, symbol: String, imageURL: (@Sendable () -> URL?)? = nil) {
        self.id = id
        self.title = title
        self.section = section
        self.symbol = symbol
        self.imageURL = imageURL
    }
}

/// A palette step that picks one value from pictures, as the theme step picks a theme (Set Space Background): the
/// step's title in the scope chip and the foot, rows under their sections in the given order, each with its picture
/// filling the icon tile where a theme row draws its swatch strip, and a check on the value in effect, which the step
/// opens on. The rows show at once with their symbols; the pictures follow, decoded off the main thread. Moving the
/// selection previews the row (`preview`); leaving the step previews nil, so the owner shows the saved value again.
public struct PaletteImageChoicePage {
    public init() {}
    public static func make(id: String, title: String, placeholder: String, symbol: String,
                            choices: [PaletteImageChoice], current: String,
                            choose: @escaping @MainActor (String) -> Void,
                            preview: @escaping @MainActor (String?) -> Void) -> PalettePageSpec {
        let rows: @MainActor ([String: CGImage]) -> [PaletteItem] = { images in
            choices.map { choice -> PaletteItem in
                var item = PaletteItem(
                    id: "option:\(choice.id)", title: choice.title,
                    accessory: choice.id == current ? PaletteStrings.chosenMark : nil, symbol: choice.symbol, section: choice.section,
                    primary: PaletteCommand(id: "choose", title: PaletteStrings.choose, symbol: "return", effect: .perform { choose(choice.id) }),
                    frecencyKey: "\(id):\(choice.id)"
                )
                item.image = images[choice.id]
                item.imageFillsTile = true
                return item
            }
        }
        // Twice the tile in pixels: sharp on a Retina screen.
        let pixels = PaletteLayout.iconBox * 2
        let sources = choices.compactMap { choice in choice.imageURL.map { (choice.id, $0) } }
        var page = PalettePageSpec(
            id: id, title: title, placeholder: placeholder, symbol: symbol,
            providers: [AsyncPaletteProvider(id: id, immediateItems: rows([:])) {
                rows(await thumbnails(sources, pixels: pixels).images)
            }],
            keepsSectionOrder: true,
            emptyQuerySelectionID: "option:\(current)"
        )
        // A preview repaints the whole window and decodes a full-size picture, so it waits for the selection to
        // rest: a held arrow key runs none until it stops, instead of one per row passed.
        let previews = PaletteRestingPreview(preview, showing: current)
        page.onHighlight = { item in previews.schedule(item.flatMap(PaletteArgumentFlow.optionValue)) }
        page.onLeave = { previews.leave() }
        return page
    }

    /// Square thumbnails (the middle of each picture), `pixels` wide, decoded on a background thread.
    nonisolated static func thumbnails(_ sources: [(String, @Sendable () -> URL?)], pixels: CGFloat) async -> Thumbnails {
        await Task.detached(priority: .userInitiated) {
            // A few decodes at a time: a hundred at once took every core while the list drew.
            let width = max(2, ProcessInfo.processInfo.activeProcessorCount / 3)
            return await withTaskGroup(of: Thumbnails.self) { group in
                var images: [String: CGImage] = [:]
                var next = sources.makeIterator()
                func add() -> Bool {
                    guard let (id, url) = next.next() else { return false }
                    group.addTask { Thumbnails(images: url().flatMap { square($0, pixels: pixels) }.map { [id: $0] } ?? [:]) }
                    return true
                }
                for _ in 0..<width where !add() { break }
                for await one in group {
                    images.merge(one.images) { first, _ in first }
                    _ = add()
                }
                return Thumbnails(images: images)
            }
        }.value
    }

    /// The images, by choice id (CGImage is immutable once made).
    // crash-allow: a let dictionary of CGImage, which is immutable once made, so sharing it across threads races nothing.
    nonisolated struct Thumbnails: @unchecked Sendable {
        let images: [String: CGImage]
    }

    /// The middle square of the picture at `url`, `pixels` wide; nil when it does not decode.
    nonisolated static func square(_ url: URL, pixels: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            // The file's own small copy when it has one big enough (a HEIC wallpaper does), else a decode.
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels * 3,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let side = min(image.width, image.height)
        let crop = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        return image.cropping(to: crop) ?? image
    }
}

/// The highlighted row's preview, run once the selection has rested for `delay` (a held arrow key moves a row every
/// 30 to 80 ms), and never twice for one value. Leaving the step drops a waiting preview and previews nil.
@MainActor final class PaletteRestingPreview {
    static let delay: TimeInterval = 0.12
    private let preview: @MainActor (String?) -> Void
    /// The rest's one-shot deadline (timed on the clock tests may pass).
    private let rest: DemandTimer
    /// Bumped by every schedule and leave, so a rest whose fire was already claimed when a newer pick came does not
    /// preview a stale value.
    private var generation = 0
    private var shown: String??
    /// A preview ran, so leaving shows the saved value again.
    private var previewed = false

    /// `showing`: the value the window shows when the step opens (the saved one), which needs no preview.
    init(_ preview: @escaping @MainActor (String?) -> Void, showing: String? = nil, clock: any Clock<Duration> = ContinuousClock()) {
        self.preview = preview
        rest = DemandTimer(owner: "palette.resting-preview", clock: clock)
        shown = showing.map { .some($0) }
    }

    func schedule(_ value: String?) {
        generation += 1
        rest.cancel()
        guard shown != .some(value) else { return }
        let generation = generation
        rest.schedule(after: .seconds(Self.delay)) { @MainActor [weak self] in
            guard let self, self.generation == generation else { return }  // a newer pick or leave
            self.show(value)
        }
    }

    func leave() {
        generation += 1
        rest.cancel()
        guard previewed else { return }
        previewed = false
        preview(nil)
    }

    private func show(_ value: String?) {
        shown = .some(value)
        previewed = true
        preview(value)
    }
}
