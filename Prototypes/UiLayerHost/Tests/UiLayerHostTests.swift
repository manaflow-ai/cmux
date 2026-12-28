import AppKit
import Foundation
import Testing
import UiShellScenes
import UiShellShootKit

@testable import UiLayerHost

@Suite struct UiLayerHostProtocolTests {
    @Test func attachIsExplicitAndCannotShareFixtureSource() {
        guard case .attach(let path) = UiLayerSource.parse(arguments: ["host", "--attach", "/tmp/cmux.sock"]) else {
            Issue.record("--attach did not select the live source")
            return
        }
        #expect(path == "/tmp/cmux.sock")
        guard case .invalid = UiLayerSource.parse(arguments: ["host", "--attach", "/tmp/cmux.sock", "--snapshot", "/tmp/state.json"]) else {
            Issue.record("--attach and --snapshot were accepted together")
            return
        }
    }

    @Test func eventCursorRequiresGapFreeBootBoundStream() throws {
        var cursor = try EventCursor(ack: [
            "type": "ack", "protocol": "cmux-events", "version": 1,
            "boot_id": "boot-a", "resume": ["latest_seq": 4, "gap": false],
        ])
        #expect(try cursor.accept(frame: [
            "type": "event", "protocol": "cmux-events", "version": 1,
            "boot_id": "boot-a", "seq": 5,
        ]) == .event)
        #expect(throws: LiveProjectionError.self) {
            _ = try cursor.accept(frame: [
                "type": "event", "protocol": "cmux-events", "version": 1,
                "boot_id": "boot-a", "seq": 7,
            ])
        }
        #expect(throws: LiveProjectionError.self) {
            _ = try EventCursor(ack: [
                "type": "ack", "protocol": "cmux-events", "version": 1,
                "boot_id": "boot-a", "resume": ["latest_seq": 4, "gap": true],
            ])
        }
    }

    @Test func identifyFingerprintAcceptsNullableOptionalIdentityFields() throws {
        let identity = try IdentifyFingerprint(result: [
            "app": "cmux NEXT", "version": "dev", "build": "test",
            "bundle_id": NSNull(), "pid": 7, "socket_path": NSNull(),
            "protocol_version": 1,
            "methods": ["system.identify", "snapshot.get", "events.stream"],
        ])
        #expect(identity.bundleID == nil)
        #expect(identity.socketPath == nil)
        #expect(identity.protocolVersion == 1)
    }
}

@MainActor
@Suite struct UiLayerHostOptionsTests {
    @Test func sizesAnimationAndLookFlagsParse() {
        let options = UiLayerHostOptions.parse(arguments: [
            "host", "--snapshot", "/tmp/s.json", "--sizes", "1470x956,bogus,100x100", "--animate", "--no-app-look",
        ])
        #expect(options.sizes == [CGSize(width: 1_470, height: 956), CGSize(width: 320, height: 240)])
        #expect(options.animate)
        #expect(!options.cycleSizes)
        #expect(!options.followsAppLook)
        #expect(UiLayerHostOptions.parse(arguments: ["host", "--sizes", "all"]).sizes == UiLayerHostOptions.allSizes)
        #expect(UiLayerHostOptions.parse(arguments: ["host"]) == UiLayerHostOptions())
    }
}

// The UI shell's shoot mode end to end: every scene opens a window and draws a PNG. Run on a display worker
// (`cmux-ci run --class light --script scripts/ci/run-swift-testing-suites.sh --arg Prototypes/UiLayerHost --display`);
// it writes Prototypes/UiLayerHost/.build/ui-shell (the step's --artifact is that folder's shots.tar).
@MainActor
// Serialized: every test opens, shows and hides windows in the one NSApp, and the shooter counts the windows a
// scene made visible, so two tests at once take and hide each other's windows (the suite hung on cmux8, 7c24f6a).
@Suite(.serialized) struct UiShellShootTests {
    @Test func shotsAreOpaqueInEachAppearance() throws {
        // A transparent 4x4 bitmap with one half-clear pixel: the copy has no clear pixel left.
        let clear = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        clear.setColor(NSColor(deviceRed: 1, green: 1, blue: 1, alpha: 0.5), atX: 1, y: 1)
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            let opaque = try UiShellShooter.opaqueCopy(of: clear, backdrop: .windowBackgroundColor, appearance: appearance)
            for x in 0..<4 {
                for y in 0..<4 {
                    #expect(opaque.colorAt(x: x, y: y)?.alphaComponent == 1, "\(name.rawValue) (\(x), \(y))")
                }
            }
            let corner = try #require(opaque.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
            #expect(name == .darkAqua ? corner.brightnessComponent < 0.5 : corner.brightnessComponent > 0.5)
        }
    }

    @Test func optionsParse() {
        let options = UiShellShootOptions.parse(arguments: ["host", "--shoot", "/tmp/out", "--scene", "tabs, keycaps"],
                                                defaultThemes: URL(fileURLWithPath: "/themes"))
        #expect(options == UiShellShootOptions(output: URL(fileURLWithPath: "/tmp/out"), scenes: ["tabs", "keycaps"],
                                               themes: URL(fileURLWithPath: "/themes")))
        #expect(UiShellShootOptions.parse(arguments: ["host", "--sizes", "all"]) == nil)
    }

    @Test func variantAppearanceAndListParse() throws {
        let themes = URL(fileURLWithPath: "/themes")
        let options = try UiShellShootOptions.parseOrThrow(
            arguments: ["host", "--shoot", "/tmp/out", "--scene", "tabs", "--variant", "Pinned Tabs Gap",
                        "--appearance", "light, Dark"], defaultThemes: themes)
        #expect(options == UiShellShootOptions(output: URL(fileURLWithPath: "/tmp/out"), scenes: ["tabs"], themes: themes,
                                               variant: "pinned-tabs-gap", appearances: [.light, .dark]))
        let list = try UiShellShootOptions.parseOrThrow(arguments: ["host", "--list"], defaultThemes: themes)
        #expect(list?.list == true)
        #expect(list?.appearances == [])
        #expect(throws: UiShellShootError.self) {
            try UiShellShootOptions.parseOrThrow(arguments: ["host", "--shoot", "/tmp/o", "--appearance", "sepia"])
        }
        #expect(UiShellShootOptions.parse(arguments: ["host", "--shoot", "/tmp/o", "--appearance", "sepia"]) == nil)
    }

    @Test func variantSlugsAndFileNames() {
        #expect(UiShellVariants.slug("Pinned Tabs Gap") == "pinned-tabs-gap")
        #expect(UiShellVariants.slug("  Busy + Unread ") == "busy-unread")
        #expect(UiShellVariants.slug("50") == "50")
        #expect(UiShellShot.fileName(scene: "tabs", variant: nil, appearance: nil, window: nil) == "tabs.png")
        #expect(UiShellShot.fileName(scene: "tabs", variant: "hover-close", appearance: .dark, window: nil)
            == "tabs-hover-close-dark.png")
        #expect(UiShellShot.fileName(scene: "toasts", variant: nil, appearance: .light, window: 2) == "toasts-light-2.png")
    }

    @Test func sceneVariantsAreTheScenesOwn() {
        var opened: [String] = []
        let scene = UiShellScene(name: "s", module: "M", variants: ["a", "b"]) { opened.append($0) }
        scene.open()
        scene.openVariant?("b")
        #expect(scene.variants == ["a", "b"])
        #expect(opened == ["a", "b"])
        #expect(UiShellScene(name: "t", module: "M") {}.variants.isEmpty)
    }

    @Test func keepingSceneReplacesPreviousObjectsOnReopen() {
        weak var first: NSObject?
        var opens = 0
        let scene = UiShellScene(name: "k", module: "M", keeping: {
            opens += 1
            let object = NSObject()
            if opens == 1 { first = object }
            return [object]
        })
        autoreleasepool { scene.open() }
        #expect(first != nil)
        autoreleasepool { scene.open() }
        #expect(first == nil, "reopening a keeping scene must release the prior shot's objects")
    }

    @Test func freshRunAndListTearDownWindows() throws {
        guard !NSScreen.screens.isEmpty else { return }
        _ = NSApplication.shared
        func makeWindow() -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: 80, height: 60),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 60))
            return window
        }
        let listed = makeWindow()
        _ = UiShellShooter.list(host: "test", scenes: [UiShellScene(name: "a", module: "M") { listed.orderFrontRegardless() }])
        #expect(listed.contentView == nil, "list must detach probed window content")

        let output = FileManager.default.temporaryDirectory.appending(path: "ui-shell-teardown-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let options = UiShellShootOptions(output: output, scenes: ["a"], themes: UiShellShoot.repoThemes)

        let fresh = makeWindow()
        _ = try UiShellShooter.run(options) { [UiShellScene(name: "a", module: "M") { fresh.orderFrontRegardless() }] }
        #expect(fresh.contentView == nil, "fresh-scene run must detach window content after snapshotting")

        let reused = makeWindow()
        _ = try UiShellShooter.run(options, scenes: [UiShellScene(name: "a", module: "M") { reused.orderFrontRegardless() }])
        #expect(reused.contentView != nil, "reused-scene run must preserve window content across looks")
        reused.orderOut(nil)
        reused.contentView = nil
        reused.close()
    }

    @Test func listsEverySceneWithVariants() {
        guard !NSScreen.screens.isEmpty else { return }
        _ = NSApplication.shared
        let listing = UiShellShooter.list(host: "cmux-ui-layer", scenes: UiShellShoot.scenes(themes: UiShellShoot.repoThemes))
        let names = listing.scenes.map(\.name)
        for name in ["tabs", "sidebar-states", "all-themes", "keycaps", "sidebar", "updated-card", "toasts"] {
            #expect(names.contains(name), "\(name) missing from --list")
        }
        #expect(listing.scenes.first { $0.name == "sidebar" }?.variants == ["rows", "expanded"])
        #expect(listing.scenes.first { $0.name == "tabs" }?.variants.contains("pinned-tabs-gap") == true)
    }

    @Test func shootsVariantInBothAppearances() throws {
        guard !NSScreen.screens.isEmpty else { return }
        let output = FileManager.default.temporaryDirectory.appending(path: "ui-shell-variant-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        _ = NSApplication.shared
        let options = UiShellShootOptions(output: output, scenes: ["tabs"], themes: UiShellShoot.repoThemes,
                                          variant: "pinned-tabs-gap", appearances: [.light, .dark])
        let receipt = try UiShellShooter.run(options) { UiShellShoot.scenes(themes: UiShellShoot.repoThemes) }
        #expect(receipt.shots.map(\.files) == [["tabs-pinned-tabs-gap-light.png"], ["tabs-pinned-tabs-gap-dark.png"]])
        #expect(receipt.shots.allSatisfy { $0.error == nil })
        let missing = try UiShellShooter.run(UiShellShootOptions(output: output, scenes: ["tabs"],
                                                                 themes: UiShellShoot.repoThemes, variant: "nope"),
                                             scenes: UiShellShoot.scenes(themes: UiShellShoot.repoThemes))
        #expect(missing.shots.first?.error?.contains("unknown variant nope") == true)
    }

    @Test func shootsEveryScene() throws {
        guard !NSScreen.screens.isEmpty else { return } // no window server: nothing to draw into
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let output = package.appending(path: ".build/ui-shell")
        try? FileManager.default.removeItem(at: output)
        _ = NSApplication.shared
        #expect(!UiShellShoot.themeColors(in: UiShellShoot.repoThemes).isEmpty)
        let receipt = try UiShellShoot.run(UiShellShootOptions(output: output, themes: UiShellShoot.repoThemes,
                                                               appearances: [.light, .dark]))
        for shot in receipt.shots {
            print("ui-shell: \(shot.scene) \(Int(shot.ms)) ms \(shot.files) \(shot.error ?? "")")
            #expect(shot.error == nil, "\(shot.scene): \(shot.error ?? "")")
            #expect(!shot.files.isEmpty, "\(shot.scene) wrote no PNG")
        }
        print("ui-shell: \(receipt.shots.count) scenes in \(Int(receipt.totalMs)) ms")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-cf", package.appending(path: ".build/ui-shell-shots.tar").path, "-C", output.path, "."]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
