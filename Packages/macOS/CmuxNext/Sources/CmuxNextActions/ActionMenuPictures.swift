import AppKit
import CmuxNextCompat

/// The pictures a person gave their own actions as icons (cmux.json `actions.<name>.icon`), at a menu row's icon size.
///
/// Each is read off the main thread when its action registers (``OwnActionRow/loadPicture(of:in:)``): a menu draws
/// what is here and never waits for the disk.
@MainActor final class ActionMenuPictures {
    /// A picture's longer side: the size of the app and file icons in cmux's other menus.
    static let side: CGFloat = 16
    private var images: [URL: NSImage] = [:]

    /// The picture last read from `file`; nil when it is not read yet, gone or no picture.
    subscript(file: URL) -> NSImage? { images[file] }

    /// Reads `file` and keeps its picture, with its shape and colors.
    func load(_ file: URL) async {
        let data = await Self.contents(of: file)
        guard let image = data.flatMap(NSImage.init(data:)), image.size.width > 0, image.size.height > 0 else {
            images[file] = nil
            return
        }
        let scale = Self.side / max(image.size.width, image.size.height)
        image.size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        images[file] = image
    }

    @concurrent private nonisolated static func contents(of file: URL) async -> Data? { try? Data(blockingContentsOf: file) }
}
