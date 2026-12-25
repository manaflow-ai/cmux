import AppKit
import CmuxNextCompat
import ImageIO
import UniformTypeIdentifiers

/// A clipboard image pasted into a terminal, as in the shipping cmux: when the
/// clipboard holds an image and no text, the image is written to a temporary
/// file and its shell-escaped path is pasted, so an agent (Claude Code, Codex)
/// or a shell receives the picture as a file. Images of any size are saved:
/// attachments have no size cap.
extension TerminalPasteboard {
    static let imageFilenamePrefix = TerminalPastedImageFile.filenamePrefix

    /// Directory for pasted images; one per user, under the temp directory.
    static var imageDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cmux-next-clipboard-images", isDirectory: true)
    }

    /// Whether the pasteboard has an image a paste could deliver.
    static func hasImage(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    /// The image as file bytes and an extension: PNG or JPEG as is, any other
    /// image (TIFF from screenshots) converted to PNG.
    /// Whether `contents` holds an image ``imageData(from:)`` can read, without encoding it.
    nonisolated static func hasImageData(_ contents: TerminalPasteboardContents) -> Bool {
        [contents.png, contents.jpeg, contents.tiff].contains { $0?.isEmpty == false }
    }

    /// The pasted image's PNG or JPEG bytes as copied, with no encode: safe on the main thread. Nil for a TIFF only.
    nonisolated static func copiedImageData(from contents: TerminalPasteboardContents) -> (data: Data, fileExtension: String)? {
        if let data = contents.png, !data.isEmpty { return (data, "png") }
        if let data = contents.jpeg, !data.isEmpty { return (data, "jpg") }
        return nil
    }

    /// The pasted image's bytes: its PNG or JPEG as copied, else its TIFF encoded as a PNG. That encode can wait
    /// seconds on page-ins for a screenshot-sized TIFF (hang-watch 3cbda935f7), so a main-actor caller runs this
    /// detached (`TerminalClipboardRequests`).
    nonisolated static func imageData(from contents: TerminalPasteboardContents) -> (data: Data, fileExtension: String)? {
        if let copied = copiedImageData(from: contents) { return copied }
        guard let tiff = contents.tiff, !tiff.isEmpty,
              let source = CGImageSourceCreateWithData(tiff as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let data = image.pngData(), !data.isEmpty else { return nil }
        return (data, "png")
    }

    /// Text a paste delivers: the pasteboard's text, or, with no text, the
    /// shell-escaped path of the clipboard image saved to a temporary file.
    static func pasteTextSavingImage(from pasteboard: NSPasteboard, directory: URL = imageDirectory) -> String? {
        pasteTextSavingImage(from: TerminalPasteboardContents(pasteboard: pasteboard), directory: directory)
    }

    /// ``pasteTextSavingImage(from:directory:)`` on contents already read.
    static func pasteTextSavingImage(from contents: TerminalPasteboardContents, directory: URL = imageDirectory) -> String? {
        if let text = pasteText(from: contents), !text.isEmpty { return text }
        return saveImage(from: contents, directory: directory).map { shellEscaped($0.path) }
    }

    /// Writes the pasteboard's image, whatever its size, to `directory`. Nil
    /// without an image or when the write fails. Blocks on the disk: callers on
    /// the main thread use ``TerminalPastedImageFile/write(_:fileExtension:directory:)``
    /// from a detached task instead.
    static func saveImage(from contents: TerminalPasteboardContents, directory: URL = imageDirectory) -> URL? {
        guard let image = imageData(from: contents) else { return nil }
        return TerminalPastedImageFile.write(image.data, fileExtension: image.fileExtension, directory: directory)
    }
}

/// The disk write of a pasted image, free of main-actor state so a detached task can run it:
/// a synchronous write on the main thread stalls it while the disk does.
nonisolated enum TerminalPastedImageFile {
    static let filenamePrefix = "clipboard-"

    private static let makeStampFormatter: @Sendable () -> DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .autoupdatingCurrent; return f
    }

    /// Writes `data` to a new file under `directory`: nil when the write fails.
    static func write(_ data: Data, fileExtension: String, directory: URL) -> URL? {
        let dict = Thread.current.threadDictionary, key = "cmux.TerminalPastedImageFile.write"
        let formatter = (dict[key] as? DateFormatter) ?? { let f = makeStampFormatter(); dict[key] = f; return f }()
        let name = "\(filenamePrefix)\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).\(fileExtension)"
        let url = directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }
}
