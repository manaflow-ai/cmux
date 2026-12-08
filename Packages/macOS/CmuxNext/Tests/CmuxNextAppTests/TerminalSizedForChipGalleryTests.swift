import AppKit
import CmuxTheme
@testable import CmuxNextDesign
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import Foundation
import Testing

// The synthesized pointer (`PointerHover.setDebugPointer`) is DEBUG-only, so `swift test -c release` skips this file.
#if DEBUG

/// The dimensions chip as the window server draws it: Liquid Glass composites only on screen, so an
/// AppKit drawing of the chip (`cacheDisplay`) shows no glass. One gallery of every look the chip has:
/// a dark and a light terminal theme, over the hatch beside a grid another device sets and over terminal
/// text, at rest, under the pointer and pressed, at the display's backing scale. Each shot is written to
/// `Packages/macOS/CmuxNext/.build/terminal-size-chip-gallery/` (`--artifact` on a fleet display step:
/// `cmux-ci run --class light --display --script scripts/ci/package-test-lane.sh --arg=suite
/// --arg=Packages/macOS/CmuxNext --arg=TerminalSizedForChipGalleryTests --artifact
/// Packages/macOS/CmuxNext/.build/terminal-size-chip-gallery`). Skipped where no window reaches the screen.
@MainActor @Suite(.serialized, .closesItsWindows) struct TerminalSizedForChipGalleryTests {
    /// A terminal theme the gallery draws in.
    struct Look: Sendable {
        let name: String
        let background: UInt32
        let foreground: UInt32
        let appearance: NSAppearance.Name
    }

    /// What lies under the chip.
    enum Ground: String, CaseIterable, Sendable {
        /// The hatch beside a narrower, shorter grid (the chip's usual place: a phone sizes the pane).
        case hatch
        /// Terminal text running under the chip.
        case text
    }

    /// The pointer's part.
    enum PointerState: String, CaseIterable, Sendable {
        case rest, hover, pressed
    }

    static let looks = [
        Look(name: "dark", background: 0x1E1E1E, foreground: 0xD4D4D4, appearance: .darkAqua),
        Look(name: "light", background: 0xFAFAFA, foreground: 0x222222, appearance: .aqua),
    ]

    /// The scene's size in points: a pane's top-trailing corner.
    static let sceneSize = CGSize(width: 320, height: 112)

    /// The grid the hatch leaves (y up): what a phone 65 columns wide shows of the pane.
    static let gridRect = CGRect(x: 0, y: 34, width: 190, height: 78)

    static let lines = [
        "aziz@mac ~/cmux % ls",
        "Packages  Sources  cmux-tui  docs",
        "aziz@mac ~/cmux % git status -sb",
        "## feat-cmux-next...origin/feat-cmux-next",
        " M Packages/macOS/CmuxNext/Sources/x.swift",
        "aziz@mac ~/cmux % swift build 2>&1 | tail",
    ]

    /// Where the shots go: the package's `.build`, which the fleet step returns as its artifact.
    static var outputDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build/terminal-size-chip-gallery")
    }

    /// A pane corner in `look`'s theme over `ground`, on screen: the window, its root view and the theme scope.
    static func scene(_ look: Look, _ ground: Ground) throws -> (window: NSWindow, root: NSView, scope: ThemeScope) {
        _ = NSApplication.shared
        let input = ThemeInput(background: ThemeRGB(hex: look.background), foreground: ThemeRGB(hex: look.foreground))
        let scope = ThemeScope(level: .room)
        scope.setOverride(try #require(ThemeSpec("Chip Gallery \(look.name)")), input: input, animated: false)
        let frame = CGRect(origin: CGPoint(x: 160, y: 160), size: sceneSize)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        window.appearance = NSAppearance(named: look.appearance)
        let ink = NSColor(srgbRed: CGFloat((look.background >> 16) & 0xFF) / 255, green: CGFloat((look.background >> 8) & 0xFF) / 255,
                          blue: CGFloat(look.background & 0xFF) / 255, alpha: 1)
        window.backgroundColor = ink
        let root = NSView(frame: CGRect(origin: .zero, size: sceneSize))
        root.wantsLayer = true
        root.layer?.backgroundColor = ink.cgColor
        window.contentView = root
        scope.root(root)
        let text = NSColor(srgbRed: CGFloat((look.foreground >> 16) & 0xFF) / 255, green: CGFloat((look.foreground >> 8) & 0xFF) / 255,
                           blue: CGFloat(look.foreground & 0xFF) / 255, alpha: 1)
        let width = ground == .hatch ? gridRect.width : sceneSize.width
        for (index, line) in lines.enumerated() {
            let label = NSTextField(labelWithString: line)
            label.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            label.textColor = text
            label.lineBreakMode = .byClipping
            let y = sceneSize.height - 18 - CGFloat(index) * 15
            guard ground == .text || y >= gridRect.minY else { continue }
            label.frame = CGRect(x: 8, y: y, width: width - 10, height: 15)
            root.addSubview(label)
        }
        if ground == .hatch {
            let hatch = TerminalSizeHatchView(frame: root.bounds)
            hatch.ground = ink.cgColor
            root.addSubview(hatch)
            hatch.show(grid: gridRect)
        }
        window.orderFrontRegardless()
        return (window, root, scope)
    }

    /// `view` at the pane's top-trailing corner, `Metrics.panelInset` in, as `TerminalHostView` places the chip.
    static func placeTopTrailing(_ view: NSView, in root: NSView) {
        let size = view.fittingSize
        let inset = Metrics.panelInset
        view.frame = CGRect(x: root.bounds.width - inset - size.width, y: root.bounds.height - inset - size.height,
                            width: size.width, height: size.height).integral
        root.layoutSubtreeIfNeeded()
    }

    /// Whether AppKit puts a window on screen here and the window server gives its image back.
    static func hostShowsWindows() async -> Bool {
        _ = NSApplication.shared
        let required = ["CMUX_TEST_REQUIRE_GUI", "CMUX_CI_DISPLAY_ROUTED"].contains { ProcessInfo.processInfo.environment[$0] == "1" }
        guard NSScreen.main != nil else { return required }
        let probe = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 8, height: 8), styleMask: [.borderless], backing: .buffered, defer: false)
        probe.isReleasedWhenClosed = false
        defer { probe.close() }
        probe.orderFrontRegardless()
        guard probe.isVisible, probe.windowNumber > 0 else { return required }
        for _ in 0..<10 {
            CATransaction.flush()
            if await probe.compositedImageWithOverlays() != nil { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return required
    }

    /// The window server's image of `window` after its fades and hover settle.
    static func capture(_ window: NSWindow) async throws -> CGImage? {
        CATransaction.flush()
        // Long enough for the chip's fade-in and a hover fill's fade (Motion's overlay and hover durations).
        try await Task.sleep(for: .milliseconds(600))
        for _ in 0..<40 {
            CATransaction.flush()
            if let image = await window.compositedImageWithOverlays()?.image { return image }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// Writes `image` as `NAME@Sx.png` and returns where.
    @discardableResult
    static func write(_ image: CGImage, name: String, scale: CGFloat) throws -> URL {
        let directory = outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "\(name)@\(Int(scale.rounded()))x.png")
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Puts `chip` in `state`: the synthesized pointer over it, and a press.
    static func apply(_ state: PointerState, to chip: TerminalSizedForChip, in window: NSWindow) throws {
        let center = chip.convert(CGPoint(x: chip.bounds.midX, y: chip.bounds.midY), to: nil)
        switch state {
        case .rest:
            PointerHover.setDebugPointer(nil, in: window)
        case .hover:
            PointerHover.setDebugPointer(center, in: window)
        case .pressed:
            PointerHover.setDebugPointer(center, in: window)
            let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: center, modifierFlags: [], timestamp: 0,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                       clickCount: 1, pressure: 1))
            chip.mouseDown(with: down)
        }
    }

    @Test(.enabled("this host puts windows on screen") { await TerminalSizedForChipGalleryTests.hostShowsWindows() })
    func everyLookOfTheChipOnScreen() async throws {
        var shots: [String] = []
        for look in Self.looks {
            for ground in Ground.allCases {
                for state in PointerState.allCases {
                    let (window, root, scope) = try Self.scene(look, ground)
                    defer {
                        PointerHover.setDebugPointer(nil, in: window)
                        window.close()
                        // The theme registry holds scopes weakly: without this the scope goes at once and
                        // the chip draws in the app's default theme, not the look's.
                        withExtendedLifetime(scope) {}
                    }
                    let chip = TerminalSizedForChip()
                    root.addSubview(chip)
                    chip.show(TerminalSizedFor(deviceName: "Aziz's iPhone", deviceKind: "iphone", sameDevice: false,
                                               grid: TerminalGridSize(columns: 65, rows: 48), symbol: "iphone"))
                    Self.placeTopTrailing(chip, in: root)
                    try Self.apply(state, to: chip, in: window)
                    let image = try #require(try await Self.capture(window), "no window server image of \(look.name) \(ground) \(state)")
                    let name = "chip-\(look.name)-\(ground.rawValue)-\(state.rawValue)"
                    try Self.write(image, name: name, scale: window.backingScaleFactor)
                    shots.append(name)
                }
            }
        }
        #expect(shots.count == Self.looks.count * Ground.allCases.count * PointerState.allCases.count)
    }
}

#endif
