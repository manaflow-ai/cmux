public import AppKit
import UniformTypeIdentifiers

public extension BrowserDownload {
    /// The file a finished row drags out and opens: its destination while it is still a regular file there; nil
    /// before then or once it is gone.
    var landedFile: URL? {
        guard status == .finished, let file = destination?.standardizedFileURL, file.isFileURL,
              (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return file
    }

    /// The system icon of the file's type, at `size` points (a new image each call).
    func fileTypeIcon(size: CGFloat) -> NSImage {
        let icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: (filename as NSString).pathExtension) ?? .data)
        let copy = icon.copy() as? NSImage ?? icon
        copy.size = NSSize(width: size, height: size)
        return copy
    }
}
