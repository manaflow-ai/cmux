import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// The Updated card's last settled picture, kept for the next launch: the card draws it in its first frame
/// while its page loads, and the page takes over in place once it reports its words, with no view shown,
/// moved or added (Leo 2026-11-28, on the relaunch after Restart to Update: "first frame is good, second
/// frame ruins it, then the settled frame is the same as the first frame so you shouldnt have torn down
/// during second frame"). Before this the card's page stayed clear until it reported (`drawn`), about
/// half a second after the first frame, and appeared then.
///
/// One picture, for one look: the card's words, its width and height in points, the interface scale and
/// the appearance (``Key``). Any other look draws no picture, as before.
@MainActor
struct SidebarUpdatedCardPicture {
    /// What the picture shows; a picture is drawn only for an equal key.
    nonisolated struct Key: Hashable, Sendable {
        var title: String
        var whatsNewTitle: String
        var width: Double
        var height: Double
        var scale: Double
        var appearance: String

        init(card: SidebarUpdatedCard, size: NSSize, scale: CGFloat, appearance: NSAppearance.Name?) {
            title = card.title
            whatsNewTitle = card.whatsNewTitle
            width = Double(size.width.rounded())
            height = Double(size.height.rounded())
            self.scale = Double(scale)
            self.appearance = appearance?.rawValue ?? ""
        }

        /// The key as kept beside its picture: its fields, one per line (no coder in the first frame's turn).
        var text: String { [title, whatsNewTitle, "\(width)", "\(height)", "\(scale)", appearance].joined(separator: "\n") }
    }

    /// Where the picture and its key are kept: the app's defaults, read from memory in the first frame (no disk read
    /// on the main thread), as the card's remembered height is. One small PNG (tens of KB) and its key.
    let defaults: UserDefaults
    static let defaultsKey = "cmux.sidebar.updatedCard.picture"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The kept picture for `key`; nil when none was kept for it.
    func load(_ key: Key) -> (image: CGImage, needsSurface: Bool)? {
        guard let kept = defaults.dictionary(forKey: Self.defaultsKey), kept["key"] as? String == key.text,
              let png = kept["png"] as? Data,
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return (image, kept["needsSurface"] as? Bool ?? false)
    }

    /// Keeps `image` as the picture of `key`, encoded on the calling thread (tests; the card encodes off the main
    /// thread and keeps the bytes with ``save(png:for:)``).
    func save(_ image: CGImage, for key: Key) {
        guard let png = image.pngData() else { return }
        save(png: png, for: key)
    }

    /// Keeps `png` (the card's picture, encoded with `CGImage.pngDataOffMain()`) as the picture of `key`.
    func save(png: Data, for key: Key, needsSurface: Bool = false) {
        defaults.set(["key": key.text, "png": png, "needsSurface": needsSurface], forKey: Self.defaultsKey)
    }
}
