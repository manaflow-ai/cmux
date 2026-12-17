import AppKit
import ObjectiveC

/// What a tooltip says at a point, and the area it is for.
struct RemoteLayerTooltipHit: Equatable {
    var text: String
    /// The area the tip belongs to, on screen: the tip hides when the pointer leaves it.
    var area: NSRect
}

/// Finds the tooltip of the view under a point, from what the helper's views said in public API. AppKit's own tooltip
/// manager cannot be asked: it is private, and it starts from tracking rects the window server drives, which never fire
/// in a window the pointer never enters. Three places hold a tooltip's words, asked in this order:
///
/// 1. `NSView.toolTip` of the view under the point or of a view around it.
/// 2. A tooltip rect a view added with `addToolTip(_:owner:userData:)`, whose owner gives the words when asked
///    (``RemoteLayerTooltipRects``).
/// 3. The accessibility help of the element under the point. SwiftUI's `.help(_:)` sets it, and a SwiftUI control is
///    no `NSView` to ask the first two of.
@MainActor
struct RemoteLayerTooltipSource {
    let rects: RemoteLayerTooltipRects

    init(rects: RemoteLayerTooltipRects = .shared) {
        self.rects = rects
    }

    /// The tooltip at `point` (window coordinates) of `window`, or nil.
    func tooltip(in window: NSWindow, at point: NSPoint) -> RemoteLayerTooltipHit? {
        guard let content = window.contentView else { return nil }
        var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
        while let current = view {
            if let text = current.toolTip, !text.isEmpty {
                return .init(text: text, area: Self.screenRect(of: current.bounds, in: current, window: window))
            }
            let local = current.convert(point, from: nil)
            if let found = rects.tooltip(of: current, at: local) {
                return .init(text: found.text, area: Self.screenRect(of: found.rect, in: current, window: window))
            }
            view = current.superview
        }
        return accessibilityHelp(in: content, window: window, at: point)
    }

    /// The help of the accessibility element under the point, or of one around it (a label inside a button that has
    /// the help), at most `depth` elements up.
    private func accessibilityHelp(in content: NSView, window: NSWindow, at point: NSPoint, depth: Int = 6) -> RemoteLayerTooltipHit? {
        let screen = window.convertPoint(toScreen: point)
        var current = content.accessibilityHitTest(screen) as? NSObject
        var left = depth
        while let object = current, left > 0, object !== window {
            guard let element = RemoteLayerAXElement(object) else { return nil }
            if let help = element.help, !help.isEmpty {
                let frame = RemoteLayerAccessibility.finite(element.frame)
                // An element that does not say where it is has no area to leave: no tip.
                guard frame.contains(screen) else { return nil }
                return .init(text: help, area: frame)
            }
            current = element.parent
            left -= 1
        }
        return nil
    }

    private static func screenRect(of rect: NSRect, in view: NSView, window: NSWindow) -> NSRect {
        window.convertToScreen(view.convert(rect.intersection(view.visibleRect), to: nil))
    }
}

/// The tooltip rects the helper's views added (`NSView.addToolTip(_:owner:userData:)`): AppKit keeps them where no
/// public call reads them back, so the three public methods that change them are recorded as they are called (as
/// ``RemoteLayerCursorCapture`` records `NSCursor.set()`). A table or an outline that gives each row its own tip adds
/// them this way.
@MainActor
final class RemoteLayerTooltipRects {
    static let shared = RemoteLayerTooltipRects()

    private struct Entry {
        var tag: NSView.ToolTipTag
        var rect: NSRect
        weak var owner: AnyObject?
        var userData: UnsafeMutableRawPointer?
    }

    private final class Entries {
        var list: [Entry] = []
    }

    /// Weak keys: a freed view's rects go with it.
    private let table = NSMapTable<NSView, Entries>.weakToStrongObjects()

    private init() {
        typealias Add = @convention(c) (NSView, Selector, NSRect, AnyObject, UnsafeMutableRawPointer?) -> NSView.ToolTipTag
        typealias Remove = @convention(c) (NSView, Selector, NSView.ToolTipTag) -> Void
        typealias RemoveAll = @convention(c) (NSView, Selector) -> Void
        let add = #selector(NSView.addToolTip(_:owner:userData:))
        if let method = class_getInstanceMethod(NSView.self, add) {
            let original = unsafeBitCast(method_getImplementation(method), to: Add.self)
            let block: @convention(block) (NSView, NSRect, AnyObject, UnsafeMutableRawPointer?) -> NSView.ToolTipTag = { [weak self] view, rect, owner, data in
                let tag = original(view, add, rect, owner, data)
                guard Thread.isMainThread else { return tag }
                // main-proof: checked on the line above (AppKit changes views on the main thread; another thread is ignored)
                MainActor.assumeIsolated { self?.added(.init(tag: tag, rect: rect, owner: owner, userData: data), to: view) }
                return tag
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
        let remove = #selector(NSView.removeToolTip(_:))
        if let method = class_getInstanceMethod(NSView.self, remove) {
            let original = unsafeBitCast(method_getImplementation(method), to: Remove.self)
            let block: @convention(block) (NSView, NSView.ToolTipTag) -> Void = { [weak self] view, tag in
                original(view, remove, tag)
                guard Thread.isMainThread else { return }
                // main-proof: checked on the line above
                MainActor.assumeIsolated { self?.table.object(forKey: view)?.list.removeAll { $0.tag == tag } }
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
        let removeAll = #selector(NSView.removeAllToolTips)
        if let method = class_getInstanceMethod(NSView.self, removeAll) {
            let original = unsafeBitCast(method_getImplementation(method), to: RemoveAll.self)
            let block: @convention(block) (NSView) -> Void = { [weak self] view in
                original(view, removeAll)
                guard Thread.isMainThread else { return }
                // main-proof: checked on the line above
                MainActor.assumeIsolated { self?.table.removeObject(forKey: view) }
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }

    private func added(_ entry: Entry, to view: NSView) {
        let entries = table.object(forKey: view) ?? Entries()
        entries.list.append(entry)
        table.setObject(entries, forKey: view)
    }

    /// How many rects `view` has now (tests).
    func count(of view: NSView) -> Int { table.object(forKey: view)?.list.count ?? 0 }

    /// The words of the newest rect of `view` that holds `point` (the view's coordinates), as its owner gives them:
    /// by `view(_:stringForToolTip:point:userData:)`, else the owner's description, as AppKit shows it. A rect whose
    /// owner is a string is skipped: that is how AppKit may keep a view's own `toolTip`, which is read from the view,
    /// and which AppKit takes away without the public calls recorded here (the words would outlive the tooltip).
    func tooltip(of view: NSView, at point: NSPoint) -> (text: String, rect: NSRect)? {
        guard let entries = table.object(forKey: view) else { return nil }
        for entry in entries.list.reversed() where entry.rect.contains(point) {
            guard let owner = entry.owner, !(owner is NSString) else { continue }
            // Asked by the method, not by a cast to `NSViewToolTipOwner`: the protocol was informal for years, and an
            // owner that implements the method without declaring it (AppKit's own views) would be read as its description.
            let asked: String? = owner.view?(view, stringForToolTip: entry.tag, point: point, userData: entry.userData)
            let text = asked ?? (owner as? NSObject)?.description ?? ""
            if !text.isEmpty { return (text, entry.rect) }
        }
        return nil
    }
}
