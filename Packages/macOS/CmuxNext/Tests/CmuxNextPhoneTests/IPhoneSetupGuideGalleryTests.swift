import AppKit
import Foundation
import ImageIO
import Testing
@testable import CmuxNextPhone

/// Set Up iPhone's stills, light and dark, for every state: looking, no phone, a phone not trusted yet, Bluetooth
/// permission, the Mac's Bluetooth off, pairing (and waiting), AssistiveTouch (test, asking, no pointer), ready
/// (Try It), a Mac that can't, a development driver set, and a failed step. Written as PNGs under
/// `iphone-setup-guide-gallery/` in the package and bundled to `iphone-setup-guide-gallery.tar` for
/// `cmux-ci run --artifact`. Runs only with `CMUX_TEST_REQUIRE_GUI` set (the fleet's opt-in for drawing tests).
@MainActor @Suite(.serialized) struct IPhoneSetupGuideGalleryTests {
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    struct Variant {
        var name: String
        var facts: IPhoneSetupGuide.Facts
        var notice: String?
    }

    static var variants: [Variant] {
        let phone = IPhoneSetupGuideTests.phone
        func facts(_ readiness: IPhoneDriverReadiness?, trusted: Bool? = true, mac: Bool? = true, pairing: Bool = false,
                   pointer: IPhoneSetupGuide.PointerCheck = .untested, setting: IPhoneDriverSetting = .default) -> IPhoneSetupGuide.Facts {
            IPhoneSetupGuide.Facts(phone: phone, trusted: trusted, readiness: readiness, macBluetoothOn: mac, pairing: pairing,
                                   pointer: pointer, setting: setting, macName: "Aziz’s MacBook Pro")
        }
        return [
            Variant(name: "looking", facts: IPhoneSetupGuide.Facts(phone: nil, looked: false)),
            Variant(name: "no-phone", facts: IPhoneSetupGuide.Facts(phone: nil, macName: "Aziz’s MacBook Pro")),
            Variant(name: "phone-not-trusted", facts: facts(.unavailable(BluetoothStrings.helperOff), trusted: false)),
            Variant(name: "needs-bluetooth-permission", facts: facts(.needsSetup(BluetoothStrings.permission))),
            Variant(name: "mac-bluetooth-off", facts: facts(.unavailable(BluetoothStrings.unavailable), mac: false)),
            Variant(name: "needs-pairing", facts: facts(.needsSetup(BluetoothStrings.pair))),
            Variant(name: "pairing-waiting", facts: facts(.needsSetup(BluetoothStrings.pair), pairing: true)),
            Variant(name: "needs-assistivetouch", facts: facts(.ready)),
            Variant(name: "assistivetouch-asking", facts: facts(.ready, pointer: .asking)),
            Variant(name: "assistivetouch-no-pointer", facts: facts(.ready, pointer: .notSeen)),
            Variant(name: "ready", facts: facts(.ready, pointer: .seen)),
            Variant(name: "unavailable", facts: facts(.unavailable(BluetoothStrings.unavailable))),
            Variant(name: "other-driver-set", facts: facts(.needsSetup(BluetoothStrings.pair), setting: .xctest)),
            Variant(name: "step-failed", facts: facts(.ready), notice: "Couldn’t reach the iPhone. Check that it’s connected."),
        ]
    }

    static func render(_ variant: Variant, dark: Bool) throws -> CGImage {
        _ = NSApplication.shared
        let guide = IPhoneSetupGuide.make(variant.facts)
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
                #expect(image.height > 160, Comment(rawValue: variant.name))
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
