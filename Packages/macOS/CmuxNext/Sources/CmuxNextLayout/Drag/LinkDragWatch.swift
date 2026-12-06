public import AppKit

/// Shift-drag a link into a split (Lawrence 2026-12-03: "if i drag a chrome link, i want to be able to hold shift to
/// then open it as a split ... idk if this will interfere with any websites tho?").
///
/// What a native drag carries, from its pasteboard types: a link, or anything else. Only a link gets the layout's
/// Shift targets and the hint. A page that handles its own drag keeps it:
/// - a page's own drag data (`setData` with its own types: Chromium's and WebKit's custom data) is the page's;
/// - an image (a file promise or image data) and files are not links, even when the image sits in a link;
/// - text is a link only when the whole selection is one web address.
public enum LinkDragPayload: Equatable, Sendable {
    case link(URL)
    case other

    /// Types a page's own `dataTransfer.setData` puts on the pasteboard (Chromium's web custom data, WebKit's custom
    /// pasteboard data): the drag is the page's.
    static func isPageData(_ type: String) -> Bool {
        type.contains("web-custom-data") || type.contains("custom-pasteboard-data") || type.contains("data-transfer-custom-data")
    }

    /// Types an image or a file drag carries: never a link.
    static func isImageOrFile(_ type: String) -> Bool {
        ["public.file-url", "public.tiff", "public.png", "public.jpeg", "public.image", "NSFilenamesPboardType",
         "com.apple.NSFilePromiseItemMetaData", "com.apple.pasteboard.promised-file-url", "com.apple.pasteboard.promised-file-content-type",
         "Apple files promise pasteboard type", "com.apple.pasteboard.promised-suggested-file-name"].contains(type)
    }

    /// Decides from the drag's `types`; `url` reads the pasteboard's URL and `text` its plain text, each at most once.
    public init(types: [String], url: () -> URL?, text: () -> String?) {
        if types.contains(where: Self.isPageData) || types.contains(where: Self.isImageOrFile) {
            self = .other
        } else if types.contains("public.url"), let link = url(), Self.isWeb(link) {
            self = .link(link)
        } else if types.contains("public.utf8-plain-text"), let link = text().flatMap(Self.singleWebAddress) {
            self = .link(link)
        } else {
            self = .other
        }
    }

    /// Reads `board` (once per drag; ``LinkDragWatch`` caches it by change count).
    public init(board: NSPasteboard) {
        self.init(types: (board.types ?? []).map(\.rawValue),
                  url: { (board.readObjects(forClasses: [NSURL.self], options: nil) as? [URL])?.first },
                  text: { board.string(forType: .string) })
    }

    public var link: URL? {
        if case .link(let url) = self { return url }
        return nil
    }

    static func isWeb(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false
    }

    /// The web address `text` is, when the whole text (trimmed) is exactly one: no spaces, http or https, a host.
    static func singleWebAddress(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 4096, !trimmed.contains(where: \.isWhitespace),
              let url = URL(string: trimmed), isWeb(url) else { return nil }
        return url
    }
}

/// Whether a native drag of a link is going on now, read where a drag is hit-tested (one per ``LayoutRootView``: its
/// hit test and its drag destination calls).
///
/// A drag is live while a drag's button is down (``dragButtons()``) and the drag pasteboard changed since the last
/// press in this App (the layout's event monitor): a click, a text selection or a tab drag that tracks the mouse
/// itself never counts, and a drag from another app (its press is not ours) does. The pasteboard is read once per
/// drag (its change count), never per move.
@MainActor
public final class LinkDragWatch {
    private let board: NSPasteboard
    private let buttons: @MainActor () -> Int
    private let flags: @MainActor () -> NSEvent.ModifierFlags
    /// The drag pasteboard's change count (`board.changeCount`; injectable for tests).
    private let count: @MainActor () -> Int
    /// The drag pasteboard's change count at the last press, and that press's time (one read per press).
    private var countAtPress: Int
    private var pressTime: TimeInterval = -1
    private var cached: (count: Int, payload: LinkDragPayload)?
    /// Pasteboard reads of drag contents, cumulative (`debug.drop_highlight` report), and the last drag's types.
    public private(set) var reads = 0
    public private(set) var lastTypes: [String] = []
    /// Why reads answered nil, cumulative (`debug.drop_highlight` report): no button down, no drag since the press.
    public private(set) var noButton = 0
    public private(set) var noDrag = 0
    /// The events hit tests answered "no button" under, by type and by whether the drag pasteboard had changed.
    public private(set) var idleEvents: [String: Int] = [:]

    /// `board`, `buttons` and `flags` are injectable for tests (the drag pasteboard, ``dragButtons()``, and the
    /// modifier keys: the mouse's state and the event being handled, which posted input sets).
    public init(board: NSPasteboard = NSPasteboard(name: .drag), buttons: @escaping @MainActor () -> Int = { LinkDragWatch.dragButtons() },
                flags: @escaping @MainActor () -> NSEvent.ModifierFlags = { LinkDragWatch.modifierFlags() },
                count: (@MainActor () -> Int)? = nil) {
        self.board = board
        self.buttons = buttons
        self.flags = flags
        self.count = count ?? { board.changeCount }
        countAtPress = self.count()
    }

    /// A drag's button is down: the event being handled is a drag (a drag session's destination calls run with one,
    /// as classic's file drop overlay found, `WindowInputRoutingContext`), or the mouse reports a button. Posted input
    /// (the live check's CGEvents) leaves `pressedMouseButtons` at 0 mid-drag (2026-12-03 trace: 29 of 30 hit tests).
    public static func dragButtons() -> Int {
        if let type = NSApp?.currentEvent?.type, Self.dragEvents.contains(type) { return 1 }
        return NSEvent.pressedMouseButtons
    }

    /// The modifier keys held now: the hardware's (`NSEvent.modifierFlags`), the event being handled, and the login
    /// session's combined state, which posted input sets too. A drag destination's hit test runs under a stale event
    /// (a cursor update), and `NSEvent.modifierFlags` missed a posted Shift there (2026-12-04 live run: Shift held at
    /// the window's edge, every hit test read `shift=false`).
    public static func modifierFlags() -> NSEvent.ModifierFlags {
        let session = NSEvent.ModifierFlags(rawValue: UInt(CGEventSource.flagsState(.combinedSessionState).rawValue))
        return NSEvent.modifierFlags.union(NSApp?.currentEvent?.modifierFlags ?? []).union(session.intersection(.deviceIndependentFlagsMask))
    }

    /// The events a drag's hit tests run under: its moves, and the press that started it (an in-App drag session keeps
    /// that press as the current event). A press in the App resets the baseline first, so a click never reads live.
    static let dragEvents: Set<NSEvent.EventType> = [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                                     .leftMouseDown, .rightMouseDown, .otherMouseDown]

    /// A press in this App (`event`; nil in tests): a drag pasteboard written before it belongs to an earlier drag.
    public func pressed(_ event: NSEvent? = nil) {
        if let event {
            guard event.timestamp != pressTime else { return }
            pressTime = event.timestamp
        }
        countAtPress = count()
    }

    /// Shift is held now.
    public var shiftHeld: Bool { flags().contains(.shift) }

    /// The link of the native drag going on now; nil when no drag is (no button down, or no drag since the last
    /// press in this App) or it carries no link.
    public func liveLink() -> URL? {
        guard buttons() != 0 else {
            noButton += 1
            let changed = count() != countAtPress
            idleEvents["\(NSApp?.currentEvent.map { String($0.type.rawValue) } ?? "none")\(changed ? "+changed" : "")", default: 0] += 1
            return nil
        }
        let now = count()
        guard now != countAtPress else {
            noDrag += 1
            return nil
        }
        if let cached, cached.count == now { return cached.payload.link }
        reads += 1
        lastTypes = (board.types ?? []).map(\.rawValue)
        let payload = LinkDragPayload(board: board)
        cached = (now, payload)
        return payload.link
    }
}
