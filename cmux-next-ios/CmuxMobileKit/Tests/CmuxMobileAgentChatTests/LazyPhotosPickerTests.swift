import Foundation
import Testing

#if os(iOS)
import ObjectiveC
import Photos
import PhotosUI
import SwiftUI
import UIKit
@testable import CmuxMobileDesign

/// SwiftUI's `photosPicker(isPresented:...)` opens the shared photo library
/// (`+[PHPhotoLibrary _sharedPhotoLibrary]`) as soon as its view's body runs. Every composer carried
/// one, so a workspace's first open paid 23 to 29 ms on the main thread for a picker nobody had
/// asked for (2026-12-04 hang tour). `lazyPhotosPicker` builds the picker on the first request.
@MainActor @Suite(.serialized) struct LazyPhotosPickerTests {
    /// Counts the calls to `+[PHPhotoLibrary _sharedPhotoLibrary]` made on the main thread. Each test reads the
    /// count around synchronous layout passes with no await between them, so no other main-actor test runs then.
    enum LibraryCalls {
        nonisolated(unsafe) static var count = 0
        static let installed: Bool = {
            let selector = NSSelectorFromString("_sharedPhotoLibrary")
            guard let method = class_getClassMethod(PHPhotoLibrary.self, selector) else { return false }
            typealias Original = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
            let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
            let counting: @convention(block) (AnyClass) -> Unmanaged<AnyObject>? = { cls in
                if Thread.isMainThread { count += 1 }
                return original(cls, selector)
            }
            method_setImplementation(method, imp_implementationWithBlock(counting))
            return true
        }()
    }

    struct Composer: View {
        let lazy: Bool
        let isPresented: Bool
        var body: some View {
            let shown = Binding.constant(isPresented)
            let items = Binding<[PhotosPickerItem]>.constant([])
            if lazy {
                Text(verbatim: "Reply").lazyPhotosPicker(isPresented: shown, selection: items, maxSelectionCount: 10, matching: .images)
            } else {
                Text(verbatim: "Reply").photosPicker(isPresented: shown, selection: items, maxSelectionCount: 10, matching: .images)
            }
        }
    }

    /// Lays `view` out in a window and returns the photo library calls the passes made.
    func libraryCalls(rendering host: UIHostingController<Composer>, in window: UIWindow) -> Int {
        let before = LibraryCalls.count
        window.rootViewController = host
        window.isHidden = false
        for _ in 0..<3 {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
        }
        return LibraryCalls.count - before
    }

    @Test func theSystemPickerOpensTheLibraryOnItsFirstRender() throws {
        try #require(LibraryCalls.installed)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        defer { window.isHidden = true }
        // The detector's control: without the lazy modifier, the first render opens the library.
        #expect(libraryCalls(rendering: UIHostingController(rootView: Composer(lazy: false, isPresented: false)), in: window) > 0)
    }

    @Test func aComposerNobodyAskedForPhotosNeverOpensTheLibrary() throws {
        try #require(LibraryCalls.installed)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: Composer(lazy: true, isPresented: false))
        #expect(libraryCalls(rendering: host, in: window) == 0)
        // Later updates (typing, streaming) still leave it alone.
        host.rootView = Composer(lazy: true, isPresented: false)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        #expect(libraryCalls(rendering: host, in: window) == 0)
    }

    @Test func theFirstRequestBuildsThePicker() async throws {
        try #require(LibraryCalls.installed)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: Composer(lazy: true, isPresented: false))
        #expect(libraryCalls(rendering: host, in: window) == 0)
        let before = LibraryCalls.count
        host.rootView = Composer(lazy: true, isPresented: true)
        // The request arms the picker in an onChange action, which lands on a later update.
        for _ in 0..<20 where LibraryCalls.count == before {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(LibraryCalls.count > before)
    }
}
#endif
