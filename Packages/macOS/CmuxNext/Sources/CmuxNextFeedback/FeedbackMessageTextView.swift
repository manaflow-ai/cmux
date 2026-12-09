import AppKit
import CmuxNextDesign
import UniformTypeIdentifiers

/// Raw image data pulled from the clipboard, converted off the main thread.
enum FeedbackPastedImage: Sendable {
    case png(Data)
    case tiff(Data)
}

/// The message box: plain text with a placeholder while empty. Escape closes the composer instead of
/// completing a word; Tab and Shift-Tab leave it (the overlay's Tab cycle holds controls); Command-Return sends.
/// Pasting image data or image/video file URLs attaches them instead of pasting raw paths.
final class FeedbackMessageTextView: NSTextView, FontSmoothingRefreshable {
    var onEdit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSubmit: (() -> Void)?
    /// Tab (false) or Shift-Tab (true).
    var onTab: ((Bool) -> Void)?
    /// Image or video URLs pasted from the clipboard.
    var onPasteFiles: (([URL]) -> Void)?
    /// Raw clipboard image data (PNG/TIFF) pasted directly from screenshot tools.
    var onPasteImageData: ((FeedbackPastedImage) -> Void)?
    /// Drawn in the text's place while the message is empty.
    var placeholder = "" { didSet { needsDisplay = true } }
    var placeholderColor: NSColor = .placeholderTextColor { didSet { needsDisplay = true } }

    override func insertTab(_ sender: Any?) { onTab?(false) }
    override func insertBacktab(_ sender: Any?) { onTab?(true) }
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL], !urls.isEmpty {
            let media = urls.filter(Self.isSupportedMediaURL)
            if !media.isEmpty {
                onPasteFiles?(media)
                return
            }
            // Non-media file copies in Finder also place a TIFF file icon on the pasteboard; never attach that icon.
            super.paste(sender)
            return
        }
        // Only treat raw PNG/TIFF clipboard payloads as image attachments when no text is on the pasteboard,
        // so pasting text/cells from rich editors or spreadsheets still pastes text.
        if pasteboard.string(forType: .string) == nil {
            if let png = pasteboard.data(forType: .png) {
                onPasteImageData?(.png(png))
                return
            }
            if let tiff = pasteboard.data(forType: .tiff) {
                onPasteImageData?(.tiff(tiff))
                return
            }
        }
        super.paste(sender)
    }

    static func isSupportedMediaURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "webm"].contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext), !type.conforms(to: .audio) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onEdit?()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let padding = textContainer?.lineFragmentPadding ?? 0
        let origin = NSPoint(x: textContainerInset.width + padding, y: textContainerInset.height)
        let width = bounds.width - origin.x * 2
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? Typography.body, .foregroundColor: placeholderColor]
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        defer { context?.restoreGState() }
        if let context { ProcessFontSmoothing.apply(to: context) }
        (placeholder as NSString).draw(with: NSRect(x: origin.x, y: origin.y, width: max(width, 1), height: bounds.height),
                                       options: [.usesLineFragmentOrigin], attributes: attributes)
    }
}
