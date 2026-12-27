import AppKit
import SwiftUI
import Testing
@testable import CmuxRemoteLayerKit

/// 2026-12-15 app campaign: an app that made its view before the helper (an `NSHostingView` passed straight into
/// `RemoteLayerHelper(name:view:)`, or an app delegate's window) had a plain `NSApplication` by then, and
/// `RemoteLayerApplication.shared` returned it: the helper drew as an inactive app and its key window was nil. The
/// helper now makes a plain one the SDK's application.
@Suite("The helper's application")
@MainActor
struct RemoteLayerApplicationTests {
    @Test("a plain NSApplication becomes the SDK's")
    func adoptsAPlainApplication() throws {
        // A second NSApplication object (never initialized, never shared) of the class AppKit makes.
        let plain = try #require(class_createInstance(NSApplication.self, 0) as? NSApplication)
        #expect(!(plain is RemoteLayerApplication))
        #expect(RemoteLayerApplication.adopt(plain))
        #expect(object_getClass(plain) == RemoteLayerApplication.self)
    }

    final class Watcher: NSObject {
        var seen = 0
        override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?,
                                   context: UnsafeMutableRawPointer?) { seen += 1 }
    }

    /// 2026-12-22: AppKit observes `NSApp` once a text field is edited, and an app may observe it itself. The observed
    /// object's class is a hidden subclass, so the helper took it for the app's own and kept drawing as an inactive app.
    @Test("a plain NSApplication something observes becomes the SDK's, and its observers keep working")
    func adoptsAnObservedApplication() throws {
        let plain = try #require(class_createInstance(NSApplication.self, 0) as? NSApplication)
        let key = "effectiveAppearance", early = Watcher(), late = Watcher()
        func change() { plain.willChangeValue(forKey: key); plain.didChangeValue(forKey: key) }
        plain.addObserver(early, forKeyPath: key, options: [], context: nil)
        #expect(object_getClass(plain) != NSApplication.self)  // else this test shows nothing

        #expect(RemoteLayerApplication.adopt(plain))
        #expect(plain is RemoteLayerApplication)
        // A field reads as focused only if the application names it: refused, both of two fields read as not focused
        // to a tool while the focus moved (80 of 80 live, 2026-12-23).
        let focused = NSSelectorFromString("accessibilityFocusedUIElement")
        let answers = class_getMethodImplementation(object_getClass(plain), focused)
        #expect(answers == class_getMethodImplementation(RemoteLayerApplication.self, focused))
        #expect(answers != class_getMethodImplementation(NSApplication.self, focused))
        plain.addObserver(late, forKeyPath: key, options: [], context: nil)
        change()
        #expect(early.seen == 1)
        #expect(late.seen == 1)

        plain.removeObserver(early, forKeyPath: key)  // raised an exception when the class was simply swapped
        change()
        #expect(early.seen == 1)
        #expect(late.seen == 2)
        #expect(plain is RemoteLayerApplication)

        plain.removeObserver(late, forKeyPath: key, context: nil)
        change()
        #expect(early.seen == 1)
        #expect(late.seen == 2)
        #expect(plain is RemoteLayerApplication)  // Foundation gave it its plain class back here
    }

    @Test("an app's own subclass something observes is kept")
    func keepsAnObservedSubclass() throws {
        let own = try #require(class_createInstance(OwnApplication.self, 0) as? NSApplication)
        let watcher = Watcher()
        own.addObserver(watcher, forKeyPath: "effectiveAppearance", options: [], context: nil)
        #expect(!RemoteLayerApplication.adopt(own))
        own.removeObserver(watcher, forKeyPath: "effectiveAppearance")
        #expect(object_getClass(own) == OwnApplication.self)
    }

    final class OwnApplication: NSApplication {}

    @Test("an app's own subclass is kept")
    func keepsASubclass() throws {
        let own = try #require(class_createInstance(OwnApplication.self, 0) as? NSApplication)
        #expect(!RemoteLayerApplication.adopt(own))
        #expect(object_getClass(own) == OwnApplication.self)
    }

    /// The way an app gets there: a window with a text field, edited, then the helper. Run first in its process it
    /// starts from a plain application; after another suite made the SDK's application it holds trivially.
    @Test("a text field edited before the helper leaves the SDK's application shared")
    func editedFieldFirst() {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 60), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = NSTextField(string: "Edited first")
        field.frame = NSRect(x: 0, y: 0, width: 120, height: 22)
        window.contentView?.addSubview(field)
        window.orderFrontRegardless()
        #expect(window.makeFirstResponder(field))
        _ = RemoteLayerHelper(name: "Test", view: NSView())
        #expect(NSApp is RemoteLayerApplication)
        window.orderOut(nil)
    }

    /// Run first in its process it reproduces the campaign's apps; after another suite made the SDK's application it
    /// holds trivially.
    @Test("a hosting view made before the helper leaves the SDK's application shared")
    func hostingViewFirst() {
        let view = NSHostingView(rootView: Text("Made first"))
        _ = RemoteLayerHelper(name: "Test", view: view)
        #expect(NSApp is RemoteLayerApplication)
    }
}
