import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
@testable import CmuxNextHomeEngine
@testable import CmuxNextOnboarding
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
@preconcurrency import ScreenCaptureKit
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct AAShadowProbeTests {
    static let size = NSSize(width: 1040, height: 560)

    static func window() -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(white: 0.97, alpha: 1).cgColor
        window.contentView = root
        window.orderFrontRegardless()
        return (window, root)
    }

    static func toast() -> NSView {
        CmuxToastView(toast: CmuxToast(id: "t", message: "Closed “New Tab”", action: .undo()), reduceTransparency: .alwaysOpaque)
    }
    static func cookie() -> NSView {
        BrowserCookieImportCard(offer: BrowserCookieImportOffer(icons: [], title: "Import sign-ins from Google Chrome", importTitle: "Import…",
                                                                notNowTitle: "Not now", neverTitle: "Never for Chrome"), reduceTransparency: .alwaysOpaque)
    }
    static func plain() -> NSView {
        let view = NSView(); view.wantsLayer = true; view.layer?.backgroundColor = NSColor.white.cgColor
        view.layer?.shadowOpacity = 0.5; view.layer?.shadowRadius = 9
        return view
    }
    static func overlay() -> NSView {
        let view = OverlaySurfaceView(material: .opaque, cornerRadius: 12); view.castShadow = PopupStyle.elevation2
        return view
    }
    static func viaProperty() -> NSView {
        let view = NSView(); view.wantsLayer = true
        let shadow = NSShadow(); shadow.shadowColor = NSColor.black.withAlphaComponent(0.5); shadow.shadowBlurRadius = 9
        view.shadow = shadow
        return view
    }

    static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

    static func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded(); CATransaction.flush()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
    }

    @Test func opacityBeforeAndAfterInsertion() throws {
        print("SHADOWPROBE os \(ProcessInfo.processInfo.operatingSystemVersionString)")
        let (window, root) = Self.window()
        let makers: [(String, () -> NSView)] = [
            ("plain layer", Self.plain), ("NSView.shadow", Self.viaProperty), ("toast", Self.toast), ("cookie card", Self.cookie),
            ("computer use preview", { TerminalComputerUsePreview() }), ("OverlaySurfaceView.castShadow", Self.overlay),
            ("chief settings tabs", { HomeChiefSettingsTabs(segmented: true) }), ("omnibar pill", { OmnibarPillView() }),
        ]
        for (name, make) in makers {
            let view = make()
            let deep = Self.all(view)
            let before = deep.map { $0.layer?.shadowOpacity ?? -1 }
            let layers = deep.map { $0.layer.map(ObjectIdentifier.init) }
            view.translatesAutoresizingMaskIntoConstraints = true
            view.frame = NSRect(x: 40, y: 40, width: 400, height: 60)
            root.addSubview(view)
            let inserted = deep.map { $0.layer?.shadowOpacity ?? -1 }
            Self.settle(window)
            let settled = deep.map { $0.layer?.shadowOpacity ?? -1 }
            let same = zip(layers, deep).allSatisfy { $0.0 == nil || $0.0 == $0.1.layer.map(ObjectIdentifier.init) }
            for i in deep.indices where max(before[i], inserted[i], settled[i]) > 0 {
                print("SHADOWPROBE \(name) | \(type(of: deep[i])) | before \(before[i]) | inserted \(inserted[i]) | settled \(settled[i]) | same layers \(same)")
            }
            deep[0].layer?.shadowOpacity = 0.4
            view.removeFromSuperview(); root.addSubview(view); Self.settle(window)
            print("SHADOWPROBE \(name) | set to 0.4 while shown, moved out and in: \(view.layer?.shadowOpacity ?? -1)")
            view.removeFromSuperview()
        }
        window.close()
    }

    @Test func calculatorCard() async throws {
        let demo = OnboardingCalculatorDemoController()
        let run = Task { @MainActor in _ = await demo.presentAndRun(anchoredTo: NSRect(x: 100, y: 100, width: 900, height: 700), level: .normal) {} }
        var turns = 0
        while demo.demoWindow == nil, turns < 200 { await Task.yield(); turns += 1 }
        if let content = demo.demoWindow?.contentView {
            for view in Self.all(content) where String(describing: type(of: view)).contains("Card") {
                print("SHADOWPROBE calculator | \(type(of: view)) | after insertion \(view.layer?.shadowOpacity ?? -1) (code sets 0.62)")
            }
        } else { print("SHADOWPROBE calculator | no window") }
        run.cancel()
        demo.dismiss(animated: false)
    }

    @Test func picture() async throws {
        let (window, root) = Self.window()
        for (column, title) in ["as the app shows it on this macOS", "same views, opacity set again after insertion"].enumerated() {
            let label = NSTextField(labelWithString: title)
            label.frame = NSRect(x: 40 + column * 510, y: 500, width: 460, height: 20)
            root.addSubview(label)
            for (row, make) in [Self.toast, Self.cookie].enumerated() {
                let view = make()
                let wanted = view.layer?.shadowOpacity ?? 0
                root.addSubview(view)
                view.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: CGFloat(40 + column * 510)),
                                             view.topAnchor.constraint(equalTo: root.topAnchor, constant: CGFloat(110 + row * 180))])
                if row == 1 { view.widthAnchor.constraint(equalToConstant: 440).isActive = true }
                if column == 1 { view.layer?.shadowOpacity = wanted }
            }
        }
        Self.settle(window)
        let id = CGWindowID(window.windowNumber)
        let content = try await SCShareableContent.currentProcess
        let shared = try #require(content.windows.first { $0.windowID == id })
        let configuration = SCStreamConfiguration()
        configuration.width = Int(Self.size.width) * 2; configuration.height = Int(Self.size.height) * 2; configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: shared), configuration: configuration)
        let out = AANestedGroupsGalleryTests.packageRoot.appending(path: ".build/shadow-probe.png")
        try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])).write(to: out)
        window.close()
    }
}
