import AppKit
import CmuxRemoteLayerWire
import SwiftUI
import Testing
@testable import CmuxRemoteLayerKit

/// A process outside the login's GUI session (a fleet CI step on some hosts) reaches no pasteboard server:
/// `NSPasteboard(name:)` is then a null reference behind its non-optional type, the drag carries nothing, and a test
/// that describes it takes the test process down ("Found a null pointer in a value of type 'NSPasteboard'").
enum PasteboardServer {
    static let reachable: Bool = {
        let board = NSPasteboard(name: NSPasteboard.Name("cmux.remote-layer.drag-tests.probe"))
        return unsafeBitCast(board, to: UInt.self) != 0
    }()
}

/// 2026-12-15 app campaign: a file browser registered its own view for file drops without implementing any of the
/// (optional) NSDraggingDestination methods, and the first file cmux dropped on it took the helper down
/// (`-[FileBrowserView draggingEntered:]: unrecognized selector`). The SDK calls only what a view implements, and
/// answers AppKit's own `draggingUpdated` (an editable image view's), which asks the dragging info for the last
/// operation. A SwiftUI drop target (`.dropDestination`) is a subview no click hits, so the SDK finds the drop's view
/// by frame, as AppKit does.
@Suite("Drops on a helper's views", .enabled(if: PasteboardServer.reachable,
                                              "this session has no pasteboard server (a CI step outside the GUI login)"))
@MainActor
struct RemoteLayerDragTests {
    /// Registered for files, no destination method of its own: as the file browser's view. NSView's own
    /// `draggingEntered` asks the dragging info for the last operation by a selector the SDK's info lacked.
    final class Registered: NSView {}

    /// Only `performDragOperation`, as a quick drop target is often written.
    final class PerformOnly: NSView {
        var dropped: [URL] = []
        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            dropped = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
            return !dropped.isEmpty
        }
    }

    /// Every method, recording the calls.
    final class Full: NSView {
        var calls: [String] = []
        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { calls.append("entered"); return .copy }
        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { calls.append("updated"); return .copy }
        override func draggingExited(_ sender: (any NSDraggingInfo)?) { calls.append("exited") }
        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { calls.append("prepare"); return true }
        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { calls.append("perform"); return true }
        override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { calls.append("conclude") }
    }

    static func session(over view: NSView) -> (RemoteLayerDragSession, NSWindow) {
        let window = RemoteLayerWindow(size: NSSize(width: 200, height: 200))
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 200)
        view.registerForDraggedTypes([.fileURL])
        window.contentView = view
        let file = RemoteLayerMessage.DragItem(type: NSPasteboard.PasteboardType.fileURL.rawValue, string: URL(fileURLWithPath: "/etc/hosts").absoluteString)
        let session = RemoteLayerDragSession(items: [file], location: NSPoint(x: 100, y: 100), operations: [.copy, .generic], window: window)
        return (session, window)
    }

    @Test("a registered view with no destination method takes no drop and keeps the helper up")
    func noMethods() throws {
        let view = Registered()
        let (session, window) = Self.session(over: view)
        defer { window.close() }
        let target = try #require(session.registeredView(in: window))
        #expect(target === view)
        for phase in [RemoteLayerMessage.DragPhase.enter, .update, .drop] {
            let (operation, accepted) = session.deliver(phase, to: target)
            #expect(operation == [])
            #expect(!accepted)
        }
    }

    @Test("a view with only performDragOperation gets the drop")
    func performOnly() throws {
        let view = PerformOnly()
        let (session, window) = Self.session(over: view)
        defer { window.close() }
        _ = session.deliver(.enter, to: view)
        let (_, accepted) = session.deliver(.drop, to: view)
        #expect(accepted)
        #expect(view.dropped == [URL(fileURLWithPath: "/etc/hosts")])
    }

    @Test("a full destination gets each call in AppKit's order")
    func full() {
        let view = Full()
        let (session, window) = Self.session(over: view)
        defer { window.close() }
        #expect(session.deliver(.enter, to: view) == (.copy, false))
        _ = session.deliver(.update, to: view)
        #expect(session.deliver(.drop, to: view) == (.copy, true))
        // A drop carries its point, so it updates the view first (as cmux's drop message always did).
        #expect(view.calls == ["entered", "updated", "updated", "prepare", "perform", "conclude"])
        let other = Full()
        let (leaving, second) = Self.session(over: other)
        defer { second.close() }
        _ = leaving.deliver(.enter, to: other)
        _ = leaving.deliver(.update, to: nil)
        #expect(other.calls == ["entered", "exited"])
    }

    @Test("a drag over an editable image view keeps the helper up")
    func imageView() throws {
        let view = NSImageView()
        view.isEditable = true
        let (session, window) = Self.session(over: view)
        defer { window.close() }
        let target = try #require(session.registeredView(in: window))
        for phase in [RemoteLayerMessage.DragPhase.enter, .update, .update, .exit] { _ = session.deliver(phase, to: target) }
    }

    final class Dropped { var urls: [URL] = [] }

    @Test("a SwiftUI drop destination gets the drop")
    func swiftUI() async throws {
        // The SDK's application before any SwiftUI view: SwiftUI observes the app it finds, which then cannot change class.
        RemoteLayerApplication.adopt(.shared)
        let dropped = Dropped()
        let view = NSHostingView(rootView: Color.clear.frame(width: 200, height: 200)
            .dropDestination(for: URL.self) { urls, _ in dropped.urls = urls; return true })
        let (session, window) = Self.session(over: view)
        defer { window.close() }
        view.unregisterDraggedTypes()
        // As in a helper: the window is ordered in (unseen) and draws, which makes SwiftUI's drop view.
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        var target: NSView?
        for _ in 0..<50 where target == nil {
            target = session.registeredView(in: window)
            if target == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let found = try #require(target, "no view of the SwiftUI drop destination is registered")
        #expect(found !== view)
        _ = session.deliver(.enter, to: found)
        let (_, accepted) = session.deliver(.drop, to: found)
        #expect(accepted)
        for _ in 0..<50 where dropped.urls.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(dropped.urls == [URL(fileURLWithPath: "/etc/hosts")])
    }
}
