import AppKit
import Foundation
import QuartzCore

// The shoot core every UI shell host shares: the leaf shell (cmux-ui-layer, UiShellShoot.swift) and the heavy-module
// hosts (cmux-ui-home, cmux-ui-settings, cmux-ui-cloud), each with its own scenes.
// `HOST --shoot DIR [--scene a,b] [--variant NAME] [--appearance light,dark] [--themes DIR]` opens the chosen scenes'
// playground windows, draws each into a PNG with cacheDisplay (no Screen Recording permission), writes
// DIR/receipt.json with each scene's time, and exits. `HOST --list` prints the scenes and their variants as JSON.
// AppKit and Foundation only: no CmuxNext module, so a host links only the modules its own scenes draw.

/// A look `--appearance` draws a scene in.
public enum UiShellAppearance: String, CaseIterable, Codable, Sendable {
    case light, dark

    public var name: NSAppearance.Name { self == .dark ? .darkAqua : .aqua }
}

/// `--shoot`, `--scene`, `--variant`, `--appearance`, `--themes` and `--list`.
public struct UiShellShootOptions: Equatable, Sendable {
    public var output: URL
    /// Scene names to shoot; empty shoots every scene.
    public var scenes: [String]
    /// The theme folder the playgrounds read (the repo's Resources/cmux-themes by default).
    public var themes: URL
    /// The variant to pick in each scene (a scene's own variant, or a label of a segmented control in its window,
    /// as a slug: "Pinned Tabs Gap" is `pinned-tabs-gap`); nil draws the scene as it opens.
    public var variant: String?
    /// The looks to draw each scene in, one PNG each (`SCENE[-VARIANT]-light.png`); empty draws the system's look
    /// with the plain names (`SCENE[-VARIANT].png`).
    public var appearances: [UiShellAppearance]
    /// `--list`: print the scenes and their variants as JSON instead of shooting.
    public var list: Bool

    public init(output: URL, scenes: [String] = [], themes: URL, variant: String? = nil,
                appearances: [UiShellAppearance] = [], list: Bool = false) {
        self.output = output
        self.scenes = scenes
        self.themes = themes
        self.variant = variant
        self.appearances = appearances
        self.list = list
    }

    /// The options when `--shoot DIR` or `--list` is given, nil otherwise.
    public static func parse(arguments: [String], defaultThemes: URL = UiShellShooter.repoThemes) -> Self? {
        try? parseOrThrow(arguments: arguments, defaultThemes: defaultThemes)
    }

    /// As ``parse(arguments:defaultThemes:)``, throwing on an unknown `--appearance`.
    public static func parseOrThrow(arguments: [String], defaultThemes: URL = UiShellShooter.repoThemes) throws -> Self? {
        var output: URL?
        var scenes: [String] = []
        var themes = defaultThemes
        var variant: String?
        var appearances: [UiShellAppearance] = []
        var list = false
        func names(_ value: String) -> [String] {
            value.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        var index = 1
        while index < arguments.count {
            let value = index + 1 < arguments.count ? arguments[index + 1] : nil
            switch (arguments[index], value) {
            case ("--list", _):
                list = true
                index += 1
            case ("--shoot", let value?):
                output = URL(fileURLWithPath: value)
                index += 2
            case ("--scene", let value?):
                scenes = names(value)
                index += 2
            case ("--variant", let value?):
                variant = value.isEmpty ? nil : UiShellVariants.slug(value)
                index += 2
            case ("--appearance", let value?):
                appearances = try names(value).map { name in
                    guard let look = UiShellAppearance(rawValue: name.lowercased()) else {
                        throw UiShellShootError.unknownAppearance(name)
                    }
                    return look
                }
                index += 2
            case ("--themes", let value?):
                themes = URL(fileURLWithPath: value)
                index += 2
            default:
                index += 1
            }
        }
        guard output != nil || list else { return nil }
        return Self(output: output ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath), scenes: scenes,
                    themes: themes, variant: variant, appearances: appearances, list: list)
    }
}

/// A scene: opens one module's playground window.
@MainActor
public struct UiShellScene {
    public let name: String
    /// The module whose views it draws.
    public let module: String
    public let open: @MainActor () -> Void
    /// The scene's own variants (`--variant`), opened by `openVariant`; when empty, a variant is a segment of a
    /// segmented control in the scene's window (``UiShellVariants``).
    public let variants: [String]
    public let openVariant: (@MainActor (String) -> Void)?

    public init(name: String, module: String, open: @escaping @MainActor () -> Void) {
        self.name = name
        self.module = module
        self.open = open
        variants = []
        openVariant = nil
    }

    /// A scene with its own variants; `open(variant)` draws one (the first when `--variant` is absent).
    public init(name: String, module: String, variants: [String], open: @escaping @MainActor (String) -> Void) {
        self.name = name
        self.module = module
        self.variants = variants
        openVariant = open
        let first = variants.first ?? ""
        self.open = { open(first) }
    }
}

/// `--variant` for a scene with no variants of its own: the labels of the segmented controls in its window (a
/// playground's page bar), picked as a person clicks them.
@MainActor
public enum UiShellVariants {
    /// "Pinned Tabs Gap" -> `pinned-tabs-gap`.
    public nonisolated static func slug(_ label: String) -> String {
        var out = ""
        for scalar in label.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty && !out.hasSuffix("-") {
                out.append("-")
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    /// Every segmented control under `view`, in view order.
    public static func segmentedControls(in view: NSView) -> [NSSegmentedControl] {
        var found: [NSSegmentedControl] = []
        if let control = view as? NSSegmentedControl { found.append(control) }
        for child in view.subviews { found += segmentedControls(in: child) }
        return found
    }

    /// Each segment's slug across `windows`' segmented controls, without repeats.
    public static func segmentSlugs(in windows: [NSWindow]) -> [String] {
        var slugs: [String] = []
        for control in windows.compactMap(\.contentView).flatMap(segmentedControls(in:)) {
            for segment in 0..<control.segmentCount {
                let slug = slug(control.label(forSegment: segment) ?? "")
                if !slug.isEmpty && !slugs.contains(slug) { slugs.append(slug) }
            }
        }
        return slugs
    }

    /// Selects the segment whose label's slug is `variant` and sends its action, as a click does; false when no
    /// segment matches.
    @discardableResult
    public static func select(_ variant: String, in windows: [NSWindow]) -> Bool {
        for control in windows.compactMap(\.contentView).flatMap(segmentedControls(in:)) {
            for segment in 0..<control.segmentCount where slug(control.label(forSegment: segment) ?? "") == variant {
                control.selectedSegment = segment
                if let action = control.action { NSApp.sendAction(action, to: control.target, from: control) }
                return true
            }
        }
        return false
    }
}

extension UiShellScene {
    /// A scene whose `open` returns what must outlive it for the shot (windows, models a view holds weakly): the
    /// scene keeps them as long as the shooter holds the scene, so a module's scene needs no static of its own.
    /// (In `UiShellVariants` until 2026-11-29, where `self.init(name:module:)` named no init: the fleet's first
    /// build of the hosts, ui shells build run 46275212249, failed here.)
    public init(name: String, module: String, keeping open: @escaping @MainActor () -> [AnyObject]) {
        let kept = UiShellKept()
        self.init(name: name, module: module) { kept.objects = open() }
    }
}

/// What a ``UiShellScene`` opened and keeps alive until the shot is done.
@MainActor
final class UiShellKept {
    var objects: [AnyObject] = []
}

/// One shot scene in the receipt.
public struct UiShellShot: Codable, Equatable, Sendable {
    public var scene: String
    public var module: String
    public var variant: String?
    public var appearance: UiShellAppearance?
    public var files: [String]
    /// Opening the window through the last PNG written.
    public var ms: Double
    public var error: String?

    public init(scene: String, module: String, variant: String? = nil, appearance: UiShellAppearance? = nil,
                files: [String] = [], ms: Double = 0, error: String? = nil) {
        self.scene = scene
        self.module = module
        self.variant = variant
        self.appearance = appearance
        self.files = files
        self.ms = ms
        self.error = error
    }

    /// `SCENE[-VARIANT][-APPEARANCE][-N].png`: N counts the scene's windows when it opens more than one.
    public static func fileName(scene: String, variant: String?, appearance: UiShellAppearance?, window: Int?) -> String {
        ([scene, variant, appearance?.rawValue, window.map(String.init)].compactMap { $0 }).joined(separator: "-") + ".png"
    }
}

public struct UiShellReceipt: Codable, Equatable, Sendable {
    public var shots: [UiShellShot]
    public var totalMs: Double
    public var themes: String
}

/// `--list`: a host's scenes and the variants `--variant` picks in each.
public struct UiShellListing: Codable, Equatable, Sendable {
    public struct Scene: Codable, Equatable, Sendable {
        public var name: String
        public var module: String
        public var variants: [String]
        /// Where `variants` come from: the scene's own (`scene`) or its window's segmented controls (`segments`).
        public var variantSource: String

        public init(name: String, module: String, variants: [String], variantSource: String) {
            self.name = name
            self.module = module
            self.variants = variants
            self.variantSource = variantSource
        }
    }

    public var host: String
    public var scenes: [Scene]

    public init(host: String, scenes: [Scene]) {
        self.host = host
        self.scenes = scenes
    }
}

@MainActor
public enum UiShellShooter {
    /// The repo's shipped theme files, found from this source file's place in the checkout.
    public nonisolated static var repoThemes: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() // Sources/<target>
            .deletingLastPathComponent().deletingLastPathComponent() // Prototypes/UiLayerHost
            .appending(path: "Resources/cmux-themes")
    }

    /// A host's `main` when `--shoot` or `--list` is given: draws `scenes(themes)`, prints a line per scene, writes
    /// the receipt and exits (0 when every scene drew, 1 when one failed, 2 when none ran); `--list` prints the
    /// listing JSON and exits 0. Returns when neither is given. `scenes` is called once per `--appearance`, so each
    /// look opens fresh windows.
    public static func runIfAsked(arguments: [String] = CommandLine.arguments,
                                  scenes: @MainActor (URL) -> [UiShellScene]) {
        let options: UiShellShootOptions
        do {
            guard let parsed = try UiShellShootOptions.parseOrThrow(arguments: arguments) else { return }
            options = parsed
        } catch {
            FileHandle.standardError.write(Data("ui-shell: \(error)\n".utf8))
            exit(64)
        }
        let app = NSApplication.shared
        // One shot: no Dock icon, no run loop of its own.
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        do {
            if options.list {
                let host = URL(fileURLWithPath: arguments.first ?? "host").lastPathComponent
                let listing = list(host: host, scenes: scenes(options.themes))
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let json = try encoder.encode(listing)
                FileHandle.standardOutput.write(json + Data("\n".utf8))
                exit(0)
            }
            let receipt = try run(options) { scenes(options.themes) }
            let failed = receipt.shots.filter { $0.error != nil }
            for shot in receipt.shots {
                print("ui-shell: \(shot.scene) \(Int(shot.ms)) ms \(shot.files.joined(separator: " "))\(shot.error.map { " ERROR \($0)" } ?? "")")
            }
            print("ui-shell: \(receipt.shots.count) shots in \(Int(receipt.totalMs)) ms -> \(options.output.path)")
            exit(failed.isEmpty ? 0 : 1)
        } catch {
            FileHandle.standardError.write(Data("ui-shell: \(error)\n".utf8))
            exit(2)
        }
    }

    /// Shoots `options.scenes` of `all` (every scene when empty) into `options.output` and writes receipt.json there.
    public static func run(_ options: UiShellShootOptions, scenes all: [UiShellScene]) throws -> UiShellReceipt {
        try run(options, tearDown: false) { all }
    }

    /// Shoots as `run(_:scenes:)` does, calling `make` once per `--appearance` so each look opens fresh windows (a
    /// playground that keeps its window would otherwise draw the second look in the first's).
    public static func run(_ options: UiShellShootOptions, scenes make: @MainActor () -> [UiShellScene]) throws -> UiShellReceipt {
        try run(options, tearDown: true, scenes: make)
    }

    private static func run(_ options: UiShellShootOptions, tearDown: Bool,
                            scenes make: @MainActor () -> [UiShellScene]) throws -> UiShellReceipt {
        let start = ContinuousClock.now
        try FileManager.default.createDirectory(at: options.output, withIntermediateDirectories: true)
        let looks: [UiShellAppearance?] = options.appearances.isEmpty ? [nil] : options.appearances
        let saved = NSApp.appearance
        defer { NSApp.appearance = saved }
        var shots: [UiShellShot] = []
        for look in looks {
            try autoreleasepool {
                if let look { NSApp.appearance = NSAppearance(named: look.name) }
                let all = make()
                let unknown = options.scenes.filter { name in !all.contains { $0.name == name } }
                guard unknown.isEmpty else {
                    throw UiShellShootError.unknownScenes(unknown, known: all.map(\.name))
                }
                let chosen = options.scenes.isEmpty ? all : all.filter { options.scenes.contains($0.name) }
                for scene in chosen {
                    shots.append(autoreleasepool {
                        shoot(scene, variant: options.variant, appearance: look, into: options.output, tearDown: tearDown)
                    })
                }
            }
        }
        let receipt = UiShellReceipt(shots: shots, totalMs: milliseconds(since: start), themes: options.themes.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(receipt).write(to: options.output.appending(path: "receipt.json"), options: .atomic)
        return receipt
    }

    /// Each scene's variants: its own, or the segments its window shows (opened, read, closed).
    public static func list(host: String, scenes: [UiShellScene]) -> UiShellListing {
        UiShellListing(host: host, scenes: scenes.map { scene in
            if !scene.variants.isEmpty {
                return .init(name: scene.name, module: scene.module, variants: scene.variants, variantSource: "scene")
            }
            return autoreleasepool {
                let opened = open(scene.open)
                defer { dismiss(opened, tearDown: true) }
                return .init(name: scene.name, module: scene.module, variants: UiShellVariants.segmentSlugs(in: opened),
                             variantSource: "segments")
            }
        })
    }

    private static func dismiss(_ windows: [NSWindow], tearDown: Bool) {
        for window in windows {
            window.orderOut(nil)
            if tearDown {
                window.contentView = nil
                window.close()
            }
        }
        if tearDown && !windows.isEmpty { CATransaction.flush() }
    }

    /// Runs `body` and gives the visible windows it opened, after one settle turn. A window counts when it was not
    /// visible before `body`, not only when it is new: a scene that keeps its window and shows it again (tabs,
    /// keycaps, toasts, sidebar-states, all-themes) opened nothing new on its second appearance, so every dark shot of
    /// those scenes read "the scene opened no window" (shootsEveryScene, 5 of 7 dark shots, on every Mac).
    private static func open(_ body: @MainActor () -> Void) -> [NSWindow] {
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        body()
        settle()
        return NSApp.windows.filter { $0.isVisible && !before.contains(ObjectIdentifier($0)) }
    }

    /// One turn for deferred layout, animations' first frame and segment actions to settle before the draw.
    private static func settle() {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
    }

    private static func shoot(_ scene: UiShellScene, variant: String?, appearance: UiShellAppearance?,
                              into output: URL, tearDown: Bool) -> UiShellShot {
        let start = ContinuousClock.now
        var shot = UiShellShot(scene: scene.name, module: scene.module, variant: variant, appearance: appearance)
        let opened: [NSWindow]
        if let variant, let openVariant = scene.openVariant {
            guard scene.variants.contains(variant) else {
                shot.error = UiShellShootError.unknownVariant(variant, scene: scene.name, known: scene.variants).description
                return shot
            }
            opened = open { openVariant(variant) }
        } else {
            opened = open(scene.open)
        }
        if let appearance {
            // A window that set no look of its own follows NSApp's; one that chose its own (a playground's
            // Light/Dark control) keeps it unless it read NSApp's when it opened.
            for window in opened where window.appearance == nil { window.appearance = NSAppearance(named: appearance.name) }
        }
        if let variant, scene.openVariant == nil {
            if UiShellVariants.select(variant, in: opened) {
                settle()
            } else {
                shot.error = UiShellShootError.unknownVariant(variant, scene: scene.name,
                                                              known: UiShellVariants.segmentSlugs(in: opened)).description
                dismiss(opened, tearDown: tearDown)
                shot.ms = milliseconds(since: start)
                return shot
            }
        }
        if opened.isEmpty { shot.error = "the scene opened no window" }
        for (index, window) in opened.enumerated() {
            let file = UiShellShot.fileName(scene: scene.name, variant: variant, appearance: appearance,
                                            window: opened.count == 1 ? nil : index + 1)
            do {
                try snapshot(window, to: output.appending(path: file))
                shot.files.append(file)
            } catch {
                shot.error = "\(file): \(error)"
            }
            dismiss([window], tearDown: tearDown)
        }
        shot.ms = milliseconds(since: start)
        return shot
    }

    /// Draws `window`'s content view into a PNG at `path`, at the window's backing scale, over the window's
    /// background in the view's appearance: `cacheDisplay` leaves what no view fills transparent (a menu's material,
    /// a window's vibrancy), so a light shot's dark text and a dark shot's white text would sit on whatever the
    /// viewer's page is (cmux#71776's menu bar shots read as dark-on-dark). Every shot is opaque.
    public static func snapshot(_ window: NSWindow, to path: URL) throws {
        try autoreleasepool {
            guard let view = window.contentView else { throw UiShellShootError.noContentView }
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let rect = view.bounds
            guard rect.width > 0, rect.height > 0, let bitmap = view.bitmapImageRepForCachingDisplay(in: rect) else {
                throw UiShellShootError.noBitmap
            }
            view.cacheDisplay(in: rect, to: bitmap)
            let opaque = try opaqueCopy(of: bitmap, backdrop: window.backgroundColor ?? .windowBackgroundColor,
                                        appearance: view.effectiveAppearance)
            guard let data = opaque.representation(using: .png, properties: [:]) else { throw UiShellShootError.noBitmap }
            try data.write(to: path, options: .atomic)
        }
    }

    /// `bitmap` drawn over `backdrop` resolved in `appearance`: every pixel's alpha is 1.
    public static func opaqueCopy(of bitmap: NSBitmapImageRep, backdrop: NSColor,
                                  appearance: NSAppearance) throws -> NSBitmapImageRep {
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: bitmap.pixelsWide,
                                         pixelsHigh: bitmap.pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: out) else { throw UiShellShootError.noBitmap }
        out.size = bitmap.size
        let bounds = NSRect(origin: .zero, size: bitmap.size)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        appearance.performAsCurrentDrawingAppearance {
            backdrop.usingColorSpace(.deviceRGB)?.withAlphaComponent(1).setFill()
            bounds.fill(using: .copy)
        }
        bitmap.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        context.flushGraphics()
        return out
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) * 1_000 + Double(elapsed.components.attoseconds) / 1e15
    }
}

public enum UiShellShootError: Error, CustomStringConvertible {
    case unknownScenes([String], known: [String])
    case unknownVariant(String, scene: String, known: [String])
    case unknownAppearance(String)
    case noContentView
    case noBitmap

    public var description: String {
        switch self {
        case .unknownScenes(let names, let known):
            "unknown scene \(names.joined(separator: ", ")); scenes: \(known.joined(separator: ", "))"
        case .unknownVariant(let name, let scene, let known):
            "unknown variant \(name) of \(scene); variants: \(known.isEmpty ? "none" : known.joined(separator: ", "))"
        case .unknownAppearance(let name): "unknown appearance \(name); appearances: light, dark"
        case .noContentView: "the window has no content view"
        case .noBitmap: "the view gave no bitmap"
        }
    }
}
