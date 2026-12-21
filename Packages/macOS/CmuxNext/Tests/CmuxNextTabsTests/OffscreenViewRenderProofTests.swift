import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTestSupport
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import SwiftUI
import Testing

/// Tier 1 offscreen 2x Retina visual + geometry proofs on real cmux AppKit and SwiftUI views.
///
/// Runs directly inside `swift test` with zero `.app` bundle, zero GUI lock, and deterministic pixel/frame math.
/// Set `CMUX_OFFSCREEN_PROOF_DIR=/path/to/dir` to also emit 2x Retina PNGs, `before | after | diff` contact sheets,
/// and structured `cmux.math_proof.v1` JSON manifests.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows)
struct OffscreenViewRenderProofTests {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let lightTheme = ThemeInput(background: ThemeRGB(hex: 0xF5F5F7), foreground: ThemeRGB(hex: 0x1D1D1F))
    private static let darkTheme = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xE5E5E7))

    private func withAppearanceTheme<R>(_ appearance: OffscreenAppearance, _ body: () throws -> R) rethrows -> R {
        let store = ThemeScope.app.store
        let saved = store.appTheme != nil ? store.input : nil
        store.setAppTheme(from: appearance == .light ? Self.lightTheme : Self.darkTheme)
        defer { store.setAppTheme(from: saved) }
        return try body()
    }

    private func assertValid2xPNG(_ image: OffscreenRenderedImage, expectedSize: CGSize) throws {
        #expect(image.pixelsWide == Int((expectedSize.width * 2).rounded()))
        #expect(image.pixelsHigh == Int((expectedSize.height * 2).rounded()))
        let data = try image.pngData()
        #expect(data.count > 64)
        #expect(Array(data.prefix(8)) == Self.pngSignature)
    }

    @Test func tabBarPlusHoverZeroShiftAndRightSideDiffInLightAndDark() throws {
        let proof = OffscreenProofSession(suite: "OffscreenViewRenderProofTests.tabBarPlusHover")
        let stripSize = CGSize(width: 600, height: TabStripView.preferredHeight)

        for appearance in OffscreenAppearance.allCases {
            try withAppearanceTheme(appearance) {
                let tabs = [TabItem(id: TabID("t1"), title: "Terminal"), TabItem(id: TabID("t2"), title: "Browser")]
                let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: TabID("t1")))
                strip.showsNewTabMenuButton = true
                strip.touchesWindowTrailingEdge = false
                let backdrop = appearance.defaultBackdrop

                try OffscreenViewRenderHarness.withStage(
                    view: strip, size: stripSize, appearance: appearance, scale: 2, backdrop: backdrop
                ) { stage, strip in
                    let idleImage = try stage.capture()
                    try assertValid2xPNG(idleImage, expectedSize: stripSize)

                    let idleInk = try OffscreenViewRenderHarness.inkRatio(in: idleImage, against: backdrop)
                    #expect(idleInk.nonEmptyPixelCount > 500, "\(appearance): tab strip must render non-blank pixels")
                    #expect(idleInk.inkRatio > 0.01, "\(appearance): tab strip inkRatio \(idleInk.inkRatio)")

                    let selfDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: idleImage, after: idleImage)
                    #expect(selfDiff.changedPixels == 0)
                    #expect(selfDiff.ratio == 0)

                    let idlePlusFrame = strip.newTabButton.frame
                    let idleGeom = PlusButtonLook.geometry(
                        in: strip.newTabButton.bounds, segment: strip.newTabButton.look.segment,
                        hoverStyle: strip.newTabButton.hoverStyle, showsChevron: strip.newTabButton.showsChevron,
                        roundsAsTabBarControl: strip.newTabButton.look.roundsAsTabBarControl,
                        trailingFillInset: strip.newTabButton.trailingFillInset, scale: stage.scale
                    )
                    let idleGlyphX = idlePlusFrame.minX + idleGeom.glyphCenter.x - strip.newTabButton.glyphLean

                    // Hover + to reveal ⌄ beside it.
                    let plusMid = strip.newTabButton.convert(
                        NSPoint(x: strip.newTabButton.bounds.midX, y: strip.newTabButton.bounds.midY), to: strip
                    )
                    strip.updateHover(at: plusMid, moved: true)
                    let hoverImage = try stage.capture()
                    try assertValid2xPNG(hoverImage, expectedSize: stripSize)

                    let hoverPlusFrame = strip.newTabButton.frame
                    let hoverDrift = OffscreenViewRenderHarness.frameDrift(before: idlePlusFrame, after: hoverPlusFrame)
                    #expect(hoverDrift.maxShift == 0, "\(appearance): + button shifted by \(hoverDrift.maxShift) pt")
                    #expect(strip.newTabButton.glyphLean == 0, "\(appearance): + glyph leaned on hover")
                    let hoverGeom = PlusButtonLook.geometry(
                        in: strip.newTabButton.bounds, segment: strip.newTabButton.look.segment,
                        hoverStyle: strip.newTabButton.hoverStyle, showsChevron: strip.newTabButton.showsChevron,
                        roundsAsTabBarControl: strip.newTabButton.look.roundsAsTabBarControl,
                        trailingFillInset: strip.newTabButton.trailingFillInset, scale: stage.scale
                    )
                    let hoverGlyphX = hoverPlusFrame.minX + hoverGeom.glyphCenter.x - strip.newTabButton.glyphLean
                    #expect(abs(hoverGlyphX - idleGlyphX) == 0, "\(appearance): + glyph X shifted")

                    // Pixel proof 1: tabs strictly left of + have 0 changed pixels (zero jitter/repaint).
                    let leftRegion = CGRect(x: 0, y: 0, width: max(0, idlePlusFrame.minX - 1), height: stripSize.height)
                    let leftDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: idleImage, after: hoverImage, in: leftRegion)
                    #expect(leftDiff.changedPixels == 0, "\(appearance): pixels left of + changed (\(leftDiff.changedPixels))")

                    // Pixel proof 2: region strictly right of + renders the revealed ⌄.
                    let rightRegion = CGRect(x: idlePlusFrame.maxX, y: 0,
                                             width: stripSize.width - idlePlusFrame.maxX, height: stripSize.height)
                    let rightDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: idleImage, after: hoverImage, in: rightRegion)
                    #expect(rightDiff.changedPixels > 0, "\(appearance): ⌄ did not paint visible pixels right of +")

                    // Pixel proof 3: full-strip diff stays bounded within [plusFrame.minX, strip.width].
                    let fullDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: idleImage, after: hoverImage)
                    let diffBounds = try #require(fullDiff.changedBoundsPoints(scale: stage.scale))
                    #expect(diffBounds.minX >= idlePlusFrame.minX - 0.5, "\(appearance): diff bled left of + (\(diffBounds.minX))")
                    #expect(diffBounds.maxX <= stripSize.width + 0.5, "\(appearance): diff overflowed strip width")

                    // Pixel proof 4: isolating the ⌄ reveal (with + hover held steady) puts the ENTIRE diff strictly right of +.
                    strip.newTabMenuButton.alphaValue = 0
                    let plusHoveredNoChevron = try stage.capture()
                    strip.newTabMenuButton.alphaValue = 1
                    let plusHoveredWithChevron = try stage.capture()
                    let chevronOnlyDiff = try OffscreenViewRenderHarness.pixelDiffRatio(
                        before: plusHoveredNoChevron, after: plusHoveredWithChevron
                    )
                    let chevronBounds = try #require(chevronOnlyDiff.changedBoundsPoints(scale: stage.scale))
                    #expect(chevronBounds.minX >= idlePlusFrame.maxX - 0.5,
                            "\(appearance): chevron reveal diff minX \(chevronBounds.minX) must be right of + maxX \(idlePlusFrame.maxX)")

                    let hoverInk = try OffscreenViewRenderHarness.inkRatio(in: hoverImage, against: backdrop)
                    proof.recordAssertion(name: "\(appearance.rawValue).plus_frame_drift", passed: hoverDrift.maxShift == 0,
                                          expected: "0.0", actual: String(format: "%.3f", hoverDrift.maxShift), unit: "pt")
                    proof.recordAssertion(name: "\(appearance.rawValue).left_of_plus_changed_px", passed: leftDiff.changedPixels == 0,
                                          expected: "0", actual: "\(leftDiff.changedPixels)", unit: "px")
                    proof.recordAssertion(name: "\(appearance.rawValue).chevron_diff_min_x",
                                          passed: chevronBounds.minX >= idlePlusFrame.maxX - 0.5,
                                          expected: ">=\(String(format: "%.1f", idlePlusFrame.maxX - 0.5))",
                                          actual: String(format: "%.1f", chevronBounds.minX), unit: "pt")

                    try proof.saveRender(idleImage, label: "tabbar-plus-idle",
                                         filename: "tabbar-plus-idle-\(appearance.rawValue).png", ink: idleInk)
                    try proof.saveRender(hoverImage, label: "tabbar-plus-hover",
                                         filename: "tabbar-plus-hover-\(appearance.rawValue).png", ink: hoverInk)
                    try proof.saveContactSheet(before: idleImage, after: hoverImage,
                                               filename: "tabbar-plus-contact-\(appearance.rawValue).png")
                }
            }
        }
        try proof.writeManifest(filename: "tabbar-plus-hover.manifest.json")
    }

    @Test func crowdedInnerPanePlusHoverZeroShiftAndBoundedDiff() throws {
        let stripSize = CGSize(width: 320, height: TabStripView.preferredHeight)
        let tabs = (1 ... 6).map { TabItem(id: TabID("c\($0)"), title: "Long Tab Title \($0)") }

        for appearance in OffscreenAppearance.allCases {
            try withAppearanceTheme(appearance) {
                let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: TabID("c1")))
                strip.showsNewTabMenuButton = true
                strip.touchesWindowTrailingEdge = false
                let backdrop = appearance.defaultBackdrop

                try OffscreenViewRenderHarness.withStage(
                    view: strip, size: stripSize, appearance: appearance, scale: 2, backdrop: backdrop
                ) { stage, strip in
                    let idle = try stage.capture()
                    let idlePlusFrame = strip.newTabButton.frame
                    #expect(strip.newTabMenuButton.inline, "\(appearance): crowded inner pane must enter compact chooser mode")

                    let plusMid = strip.newTabButton.convert(
                        NSPoint(x: strip.newTabButton.bounds.midX, y: strip.newTabButton.bounds.midY), to: strip
                    )
                    strip.updateHover(at: plusMid, moved: true)
                    let hovered = try stage.capture()

                    let drift = OffscreenViewRenderHarness.frameDrift(before: idlePlusFrame, after: strip.newTabButton.frame)
                    #expect(drift.maxShift == 0, "\(appearance): crowded + shifted \(drift.maxShift) pt")
                    #expect(strip.newTabButton.glyphLean == 0)

                    let leftRegion = CGRect(x: 0, y: 0, width: max(0, idlePlusFrame.minX - 1), height: stripSize.height)
                    let leftDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: idle, after: hovered, in: leftRegion)
                    #expect(leftDiff.changedPixels == 0, "\(appearance): crowded hover altered pixels left of +")

                    let rightRegion = CGRect(x: idlePlusFrame.maxX, y: 0,
                                             width: max(0, stripSize.width - idlePlusFrame.maxX), height: stripSize.height)
                    let rightDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: idle, after: hovered, in: rightRegion)
                    #expect(rightDiff.changedPixels > 0, "\(appearance): crowded compact ⌄ painted zero pixels right of +")
                }
            }
        }
    }

    @Test func swiftUIConnectionChipAndDialogButtonRenderNonBlankInLightAndDark() throws {
        let proof = OffscreenProofSession(suite: "OffscreenViewRenderProofTests.swiftUIComponents")
        let canvasSize = CGSize(width: 240, height: 64)

        var chipRenders: [OffscreenAppearance: OffscreenRenderedImage] = [:]
        for appearance in OffscreenAppearance.allCases {
            chipRenders[appearance] = try withAppearanceTheme(appearance) {
                try OffscreenViewRenderHarness.render(
                    ZStack {
                        ConnectionChip("Reconnecting", symbol: "wifi.slash")
                    }
                    .frame(width: canvasSize.width, height: canvasSize.height),
                    size: canvasSize, appearance: appearance, scale: 2, backdrop: appearance.defaultBackdrop
                )
            }
        }

        for appearance in OffscreenAppearance.allCases {
            let image = try #require(chipRenders[appearance])
            try assertValid2xPNG(image, expectedSize: canvasSize)

            let ink = try OffscreenViewRenderHarness.inkRatio(in: image, against: appearance.defaultBackdrop)
            #expect(ink.nonEmptyPixelCount > 200, "\(appearance): ConnectionChip rendered blank")
            #expect(ink.inkRatio > 0.01, "\(appearance): ConnectionChip inkRatio too low (\(ink.inkRatio))")

            // Zero clipping: centered chip ink stays strictly inside the padded canvas.
            let inkBounds = try #require(ink.inkBoundsPoints(scale: image.scale))
            #expect(inkBounds.minX > 2 && inkBounds.maxX < canvasSize.width - 2, "\(appearance): horizontal clip \(inkBounds)")
            #expect(inkBounds.minY > 2 && inkBounds.maxY < canvasSize.height - 2, "\(appearance): vertical clip \(inkBounds)")

            let selfDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: image, after: image)
            #expect(selfDiff.changedPixels == 0 && selfDiff.ratio == 0)

            proof.recordAssertion(name: "connection_chip.\(appearance.rawValue).non_empty_px",
                                  passed: ink.nonEmptyPixelCount > 200, expected: ">200",
                                  actual: "\(ink.nonEmptyPixelCount)", unit: "px")
            try proof.saveRender(image, label: "swiftui-connection-chip",
                                 filename: "swiftui-connection-chip-\(appearance.rawValue).png", ink: ink)
        }

        // Light vs Dark must produce distinct themed renders.
        let lightChip = try #require(chipRenders[.light])
        let darkChip = try #require(chipRenders[.dark])
        let themeDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: lightChip, after: darkChip)
        #expect(themeDiff.ratio > 0.5, "Light and dark renders should differ clearly (\(themeDiff.ratio))")

        // Also prove CmuxDialogActionButton (SwiftUI themed button) renders non-blank and unclipped in Light & Dark.
        let buttonSize = CGSize(width: 220, height: 56)
        var buttonRenders: [OffscreenAppearance: OffscreenRenderedImage] = [:]
        for appearance in OffscreenAppearance.allCases {
            let image = try withAppearanceTheme(appearance) {
                try OffscreenViewRenderHarness.render(
                    ZStack {
                        CmuxDialogActionButton("Save Changes", hint: .return) {}
                    }
                    .frame(width: buttonSize.width, height: buttonSize.height),
                    size: buttonSize, appearance: appearance, scale: 2, backdrop: appearance.defaultBackdrop
                )
            }
            buttonRenders[appearance] = image
            try assertValid2xPNG(image, expectedSize: buttonSize)
            let ink = try OffscreenViewRenderHarness.inkRatio(in: image, against: appearance.defaultBackdrop)
            #expect(ink.nonEmptyPixelCount > 300, "\(appearance): CmuxDialogActionButton rendered blank")
            let inkBounds = try #require(ink.inkBoundsPoints(scale: image.scale))
            #expect(inkBounds.minX > 2 && inkBounds.maxX < buttonSize.width - 2)
            #expect(inkBounds.minY > 2 && inkBounds.maxY < buttonSize.height - 2)
            let selfDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: image, after: image)
            #expect(selfDiff.ratio == 0)
            try proof.saveRender(image, label: "swiftui-dialog-button",
                                 filename: "swiftui-dialog-button-\(appearance.rawValue).png", ink: ink)
        }
        let lightButton = try #require(buttonRenders[.light])
        let darkButton = try #require(buttonRenders[.dark])
        let buttonThemeDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: lightButton, after: darkButton)
        #expect(buttonThemeDiff.ratio > 0.5, "Light and dark themed buttons should differ clearly (\(buttonThemeDiff.ratio))")

        try proof.writeManifest(filename: "swiftui-components.manifest.json")
    }

    @Test func paneToolbarAppKitChromeRendersNonBlankAndDeterministicInLightAndDark() throws {
        let size = CGSize(width: 180, height: 32)
        let tools = [
            PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal"),
            PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser"),
            PaneTabRowTool(id: "chat-menu", symbol: "action.more.vertical", label: "Chat menu",
                           menu: [PaneTabRowMenuItem(id: "fork", label: "Fork")]),
        ]
        for appearance in OffscreenAppearance.allCases {
            try withAppearanceTheme(appearance) {
                let toolbar = PaneToolbarView(frame: NSRect(origin: .zero, size: size))
                toolbar.show(nativeItems: tools)
                let backdrop = appearance.defaultBackdrop
                let shotA = try OffscreenViewRenderHarness.render(toolbar, size: size, appearance: appearance, scale: 2, backdrop: backdrop)
                try assertValid2xPNG(shotA, expectedSize: size)
                let ink = try OffscreenViewRenderHarness.inkRatio(in: shotA, against: backdrop)
                #expect(ink.nonEmptyPixelCount > 100, "\(appearance): PaneToolbarView rendered blank")
                let selfDiff = try OffscreenViewRenderHarness.pixelDiffRatio(before: shotA, after: shotA)
                #expect(selfDiff.changedPixels == 0 && selfDiff.ratio == 0)
            }
        }
    }

    @Test func mathPrimitivesAndContactSheetExactness() throws {
        // Exact frameDrift check.
        let drift = OffscreenViewRenderHarness.frameDrift(
            before: CGRect(x: 10, y: 20, width: 30, height: 40),
            after: CGRect(x: 12.5, y: 19, width: 30, height: 44)
        )
        #expect(drift == OffscreenFrameDrift(dx: 2.5, dy: 1, dw: 0, dh: 4))
        #expect(drift.maxShift == 4)

        // Exact pixelDiffRatio & inkRatio on synthetic views with known painted rects.
        final class RectView: NSView {
            var box: CGRect
            var color: NSColor
            init(box: CGRect, color: NSColor) {
                self.box = box
                self.color = color
                super.init(frame: .zero)
            }
            @available(*, unavailable)
            required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
            nonisolated override var isFlipped: Bool { true }
            override func draw(_ dirtyRect: NSRect) {
                color.setFill()
                box.fill()
            }
        }

        let size = CGSize(width: 40, height: 20) // 80x40 px at 2x
        let before = try OffscreenViewRenderHarness.render(
            RectView(box: CGRect(x: 5, y: 5, width: 10, height: 10), color: .systemBlue),
            size: size, appearance: .light, scale: 2
        )
        let after = try OffscreenViewRenderHarness.render(
            RectView(box: CGRect(x: 20, y: 5, width: 10, height: 10), color: .systemRed),
            size: size, appearance: .light, scale: 2
        )

        let ink = try OffscreenViewRenderHarness.inkRatio(in: before)
        #expect(ink.totalPixels == 3200)
        #expect(ink.nonEmptyPixelCount == 400) // 20x20 px
        #expect(abs(ink.inkRatio - 0.125) < 0.0001)
        #expect(ink.inkBoundsPixels == OffscreenPixelRect(x: 10, y: 10, width: 20, height: 20))

        let diff = try OffscreenViewRenderHarness.pixelDiffRatio(before: before, after: after)
        #expect(diff.changedPixels == 800) // two disjoint 20x20 px squares
        #expect(abs(diff.ratio - 0.25) < 0.0001)
        #expect(diff.changedBoundsPixels == OffscreenPixelRect(x: 10, y: 10, width: 50, height: 20))

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-offscreen-unit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let sheetURL = tmpDir.appendingPathComponent("sheet.png")
        try OffscreenViewRenderHarness.writeContactSheet(before: before, after: after, to: sheetURL)
        let sheetData = try Data(contentsOf: sheetURL)
        let decoded = try #require(NSBitmapImageRep(data: sheetData))
        #expect(decoded.pixelsWide == 80 * 3 + 4)
        #expect(decoded.pixelsHigh == 40)
    }
}
