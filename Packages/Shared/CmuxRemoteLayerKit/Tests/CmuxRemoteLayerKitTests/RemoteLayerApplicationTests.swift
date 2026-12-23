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

    final class OwnApplication: NSApplication {}

    @Test("an app's own subclass is kept")
    func keepsASubclass() throws {
        let own = try #require(class_createInstance(OwnApplication.self, 0) as? NSApplication)
        #expect(!RemoteLayerApplication.adopt(own))
        #expect(object_getClass(own) == OwnApplication.self)
    }

    /// Run first in its process it reproduces the campaign's apps; after another suite made the SDK's application it
    /// holds trivially.
    @Test("a hosting view made before the helper leaves the SDK's application shared")
    func hostingViewFirst() {
        let view = NSHostingView(rootView: Text("Made first"))
        _ = RemoteLayerHelper(name: "Test", view: view)
        print("NSAPP before the check: \(NSStringFromClass(object_getClass(NSApp)!)) observed \(NSApp.observationInfo != nil)")
        #expect(NSApp is RemoteLayerApplication)
    }
}
