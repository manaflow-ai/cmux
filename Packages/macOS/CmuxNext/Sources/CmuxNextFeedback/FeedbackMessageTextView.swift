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
final class FeedbackMessageTextView: NSTextView {
    var onEdit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSubmit: (() -> Void)?
    /// Tab (false) or Shift-Tab (true).
    var onTab: ((Bool) -> Void)?
    /// Image or video URLs pasted from the clipboard.
    var onPasteFiles: (([URL]) -> Void)?
    /// Raw clipboard image data (PNG/TIFF) pasted directly from screenshot tools.
    var onPasteImageData: ((FeedbackPastedImage) -> Void)?
    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm"]
    private var cachedPlaceholderNSString: NSString = ""
    private var cachedPlaceholderAttrs: (font: NSFont, color: NSColor, attrs: [NSAttributedString.Key: Any])?

    /// Drawn in the text's place while the message is empty.
    var placeholder = "" {
        didSet {
            guard placeholder != oldValue else { return }
            cachedPlaceholderNSString = placeholder as NSString
            needsDisplay = true
        }
    }
    var placeholderColor: NSColor = .placeholderTextColor { didSet { if placeholderColor != oldValue { needsDisplay = true } } }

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
        if Self.videoExtensions.contains(ext) { return true }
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
        let resolvedFont = font ?? Typography.body
        let attributes: [NSAttributedString.Key: Any]
        if let cached = cachedPlaceholderAttrs, cached.font == resolvedFont, cached.color == placeholderColor {
            attributes = cached.attrs
        } else {
            let built: [NSAttributedString.Key: Any] = [.font: resolvedFont, .foregroundColor: placeholderColor]
            cachedPlaceholderAttrs = (resolvedFont, placeholderColor, built)
            attributes = built
        }
        cachedPlaceholderNSString.draw(with: NSRect(x: origin.x, y: origin.y, width: max(width, 1), height: bounds.height),
                                       options: [.usesLineFragmentOrigin], attributes: attributes)
    }
}
