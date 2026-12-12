import AppKit
import Foundation
import ImageIO
import Testing
@testable import CmuxNextPhone

/// Set Up iPhone Use's stills, light and dark, for every state: no phone, none ready, each way partly set up, all
/// ready, a chosen driver, an unavailable way and a failed step. Written as PNGs under
/// `iphone-setup-guide-gallery/` in the package and bundled to `iphone-setup-guide-gallery.tar` for
/// `cmux-ci run --artifact`. Runs only with `CMUX_TEST_REQUIRE_GUI` set (the fleet's opt-in for drawing tests).
@MainActor @Suite(.serialized) struct IPhoneSetupGuideGalleryTests {
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    struct Variant {
        var name: String
        var phone: PhoneDevice?
        var readiness: [IPhoneDriverKind: IPhoneDriverReadiness]
        var setting: IPhoneDriverSetting = .auto
        var notice: String?
    }

    static var variants: [Variant] {
        let phone = IPhoneSetupGuideTests.phone
        let none = IPhoneSetupGuideTests.noneReady
        return [
            Variant(name: "no-phone", phone: nil, readiness: [:]),
            Variant(name: "none-ready", phone: phone, readiness: none),
            Variant(name: "helper-off", phone: phone, readiness: [
                .xctest: .needsSetup(XCTestSetupStep.notConnected), .bluetooth: .unavailable(BluetoothStrings.helperOff),
                .mirroring: .unavailable(MirroringStrings.helperOff)]),
            Variant(name: "mirroring-ready", phone: phone, readiness: none.merging([.mirroring: .ready]) { $1 }),
            Variant(name: "bluetooth-ready", phone: phone, readiness: none.merging([.bluetooth: .ready]) { $1 }),
            Variant(name: "developer-install", phone: phone, readiness: none.merging([.xctest: .needsSetup(XCTestSetupStep.installDriver)]) { $1 }),
            Variant(name: "developer-ready", phone: phone, readiness: none.merging([.xctest: .ready]) { $1 }),
            Variant(name: "all-ready", phone: phone, readiness: [.xctest: .ready, .bluetooth: .ready, .mirroring: .ready]),
            Variant(name: "chosen-bluetooth", phone: phone, readiness: [.xctest: .ready, .bluetooth: .ready, .mirroring: .ready],
                    setting: .bluetooth),
            Variant(name: "chosen-not-ready", phone: phone, readiness: none.merging([.xctest: .ready]) { $1 }, setting: .mirroring),
            Variant(name: "unavailable", phone: phone, readiness: [
                .xctest: .needsSetup(XCTestSetupStep.automation), .bluetooth: .unavailable(BluetoothStrings.unavailable),
                .mirroring: .unavailable(MirroringStrings.otherPhone)]),
            Variant(name: "step-failed", phone: phone, readiness: none.merging([.xctest: .needsSetup(XCTestSetupStep.installDriver)]) { $1 },
                    notice: "Couldn’t reach the iPhone. Check that it’s connected."),
        ]
    }

    static func render(_ variant: Variant, dark: Bool) throws -> CGImage {
        _ = NSApplication.shared
        let guide = IPhoneSetupGuide.make(phone: variant.phone, readiness: variant.readiness, setting: variant.setting)
        let view = IPhoneSetupGuideView()
        view.notice = variant.notice
        view.show(guide)
        view.translatesAutoresizingMaskIntoConstraints = false
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.appearance = appearance
        let size = NSSize(width: IPhoneSetupGuideView.width, height: max(view.fittingSize.height, 200))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 100, y: 100), size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        let root = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        root.material = .windowBackground
        root.blendingMode = .behindWindow
        root.state = .active
        root.appearance = appearance
        window.contentView = root
        root.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            view.topAnchor.constraint(equalTo: root.topAnchor),
        ])
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        let height = view.fittingSize.height
        window.setContentSize(NSSize(width: size.width, height: height))
        root.layoutSubtreeIfNeeded()
        for child in all(root) { child.needsDisplay = true; child.displayIfNeeded() }
        CATransaction.flush()
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        let image = try #require(rep.cgImage)
        window.close()
        return image
    }

    static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let out = Self.packageRoot.appending(path: "iphone-setup-guide-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for variant in Self.variants {
            for (mode, dark) in [("light", false), ("dark", true)] {
                let image = try Self.render(variant, dark: dark)
                #expect(image.height > 200, Comment(rawValue: variant.name))
                let url = out.appending(path: "\(variant.name)-\(mode).png")
                let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
                CGImageDestinationAddImage(dest, image, nil)
                #expect(CGImageDestinationFinalize(dest))
            }
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = Self.packageRoot
        tar.arguments = ["cf", "iphone-setup-guide-gallery.tar", "iphone-setup-guide-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
