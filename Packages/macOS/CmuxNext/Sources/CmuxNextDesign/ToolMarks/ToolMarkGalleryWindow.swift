public import AppKit

/// Debug: Tool Icon Gallery (DEV and NIGHTLY, from the Toast Playground's Open Tool Icon Gallery button): the
/// Computer Use and Browser Use icon directions (``ToolMarkDirection``) drawn live by the app's own mark renderer,
/// light above dark (``ToolMarkGallerySheet``). The shipped raster tiles live in the webviews' bundle, so the
/// Current column here is empty; `AAToolMarksGalleryTests` draws it from the PNGs.
///
/// ```swift
/// let gallery = ToolMarkGalleryWindow()
/// gallery.show()
/// ```
@MainActor
public final class ToolMarkGalleryWindow {
    private var window: NSWindow?

    public init() {}

    /// The gallery's window, once opened (tests, captures).
    public var shownWindow: NSWindow? { window }

    /// Opens the gallery, or brings it to the front, drawn afresh.
    public func show() {
        let window = window ?? makeWindow()
        self.window = window
        let images = [false, true].compactMap { ToolMarkGallerySheet(dark: $0, current: [:]).image() }
        let stack = NSStackView(views: images.map { image in
            let view = NSImageView(image: NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2)))
            view.imageScaling = .scaleNone
            return view
        })
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        let document = FlippedDocumentView()
        document.addSubview(stack)
        stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
        document.frame = stack.frame
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = document
        window.contentView = scroll
        // Wide enough for every direction column, up to the screen's width.
        let width = min(document.frame.width, window.screen?.visibleFrame.width ?? document.frame.width)
        window.setContentSize(NSSize(width: width, height: min(document.frame.height, 900)))
        window.makeKeyAndOrderFront(nil)
    }

    /// A top-left-origin document, so the light sheet sits at the top of the scroll view.
    private final class FlippedDocumentView: NSView {
        override var isFlipped: Bool { true }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 820),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Tool Icon Gallery"
        window.isReleasedWhenClosed = false
        window.setAccessibilityIdentifier("cmux.toolMarkGallery")
        window.center()
        return window
    }
}
