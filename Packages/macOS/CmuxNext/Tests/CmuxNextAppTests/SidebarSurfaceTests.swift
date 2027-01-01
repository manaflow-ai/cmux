import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextSettings
@testable import CmuxNextSidebar
import CmuxNextDesignTestSupport
import Testing

extension MainPaneGutterSuites {
    /// `appearance.sidebarSurface` (Leo 2026-10-12): by default the sidebar draws the main pane's own
    /// surface, with no shade of its own while pane outlines part them and a faint step beside the
    /// default flush, divided panes; "separate" keeps the old look, where the sidebar and the
    /// chrome around the curved main pane are shaded darker than the pane. The setting applies live,
    /// from cmux.json through the settings applier to the open window.
    @MainActor struct SidebarSurfaceTests {
        /// A window root in a titled, full-size-content window, as the app shows it, sidebar shown.
        func openRoot() -> (NSWindow, WindowRootView) {
            _ = NSApplication.shared
            let root = WindowRootView(sidebar: SidebarContainerView(model: SidebarModel()))
            let window = NSWindow(contentRect: root.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.titlebarAppearsTransparent = true
            window.contentView = root
            root.needsLayout = true
            root.layoutSubtreeIfNeeded()
            return (window, root)
        }

        /// Loads `json` as the cmux.json, the way a settings load applies it. These cases measure the
        /// `default` chrome style's surfaces (curved main pane), so a file without
        /// `appearance.chromeStyle` pins it: the app's default is flat (no card) since 2026-11-07. The
        /// flush corner (`chrome.cornerFlush`), the default over that style, shades the sidebar as part
        /// of its one frame and has its own suites, so these pin it off.
        @discardableResult
        func load(_ json: JSONValue) -> [SettingsDiagnostic] {
            MainPaneGutterSuites.pinsCornerFlushOff(true)
            var members = json.objectValue ?? [:]
            var look = members["appearance"]?.objectValue ?? [:]
            if look["chromeStyle"] == nil { look["chromeStyle"] = .string("shell") }
            members["appearance"] = .object(look)
            let snapshot = CmuxConfigSnapshot.parse(.object(members), validDensities: SettingsApplier.validDensities,
                                                    validMetrics: SettingsApplier.validMetrics)
            return SettingsApplier(registry: ActionRegistry.standard()).apply(snapshot)
        }

        func appearance(_ members: [String: JSONValue]) -> JSONValue {
            .object(["appearance": .object(members)])
        }

        /// `appearance` members with outlined panes (`layout.paneSeparation` borders): the pane
        /// outlines part the sidebar from the main pane, so the shared surface takes no step. Inside
        /// the curved main pane the default separation is dividers, which draws no outline.
        func outlined(_ members: [String: JSONValue] = [:]) -> JSONValue {
            .object(["appearance": .object(members), "layout": .object(["paneSeparation": .string("borders")])])
        }

        /// The color the window shows at `point` (root coordinates) under its chrome: the window's
        /// one surface, under the main pane's chrome shade where that shade covers the point.
        func background(at point: CGPoint, in root: WindowRootView) -> ThemeRGB {
            let surface = root.themeTokens.surfaceBackground.withAlpha(1)
            let shade = root.mainPaneShade.layer?.sublayers?.lazy.compactMap { $0 as? CAShapeLayer }.first
            guard let shade, let path = shade.path, path.contains(point, using: .evenOdd),
                  let fill = shade.fillColor.flatMap({ NSColor(cgColor: $0) })?.usingColorSpace(.sRGB) else { return surface }
            return ThemeRGB(red: Double(fill.redComponent), green: Double(fill.greenComponent), blue: Double(fill.blueComponent),
                            alpha: Double(fill.alphaComponent)).composited(over: surface)
        }

        func sidebarBackground(_ root: WindowRootView) -> ThemeRGB {
            background(at: CGPoint(x: root.sidebar.frame.midX, y: root.sidebar.frame.midY), in: root)
        }

        func mainPaneBackground(_ root: WindowRootView) -> ThemeRGB {
            background(at: CGPoint(x: root.contentHost.frame.midX, y: root.contentHost.frame.midY), in: root)
        }

        /// The sidebar's shaded look before this setting: black at the main pane's chrome shade over
        /// the surface.
        func separateSidebar(_ root: WindowRootView) -> ThemeRGB {
            let alpha = root.themeTokens.isDark ? ChromeTunables.mainPaneShadeDark.value : ChromeTunables.mainPaneShadeLight.value
            return ThemeRGB.black.withAlpha(alpha).composited(over: root.themeTokens.surfaceBackground.withAlpha(1))
        }

        func same(_ a: ThemeRGB, _ b: ThemeRGB) -> Bool {
            abs(a.red - b.red) < 0.002 && abs(a.green - b.green) < 0.002 && abs(a.blue - b.blue) < 0.002
        }

        /// Waits for the window to follow a settings change (the main pane observes the settings).
        func settle(_ root: WindowRootView, until condition: () -> Bool) async {
            for _ in 0..<150 where !condition() {
                try? await Task.sleep(for: .milliseconds(10))
                root.layoutSubtreeIfNeeded()
            }
        }

        @Test func withPaneOutlinesTheSidebarDrawsTheMainPanesSurface() async {
            let saved = DesignSettingsHeld.Snapshot.take()
            defer { load(.object([:])); MainPaneGutterSuites.pinsCornerFlushOff(false); saved.restore() }
            load(outlined())
            let (window, root) = openRoot()
            defer { window.close() }
            await settle(root) { same(sidebarBackground(root), mainPaneBackground(root)) }
            #expect(same(sidebarBackground(root), mainPaneBackground(root)))
            #expect(same(mainPaneBackground(root), root.themeTokens.surfaceBackground.withAlpha(1)))
        }

        @Test func separateKeepsTheOldShadedSidebar() async {
            let saved = DesignSettingsHeld.Snapshot.take()
            defer { load(.object([:])); MainPaneGutterSuites.pinsCornerFlushOff(false); saved.restore() }
            load(appearance(["sidebarSurface": .string("separate")]))
            let (window, root) = openRoot()
            defer { window.close() }
            await settle(root) { same(sidebarBackground(root), separateSidebar(root)) }
            #expect(same(sidebarBackground(root), separateSidebar(root)))
            #expect(same(mainPaneBackground(root), root.themeTokens.surfaceBackground.withAlpha(1)))
        }

        @Test func switchingTheSettingRepaintsTheOpenWindow() async {
            let saved = DesignSettingsHeld.Snapshot.take()
            defer { load(.object([:])); MainPaneGutterSuites.pinsCornerFlushOff(false); saved.restore() }
            load(outlined())
            let (window, root) = openRoot()
            defer { window.close() }

            load(outlined(["sidebarSurface": .string("separate")]))
            await settle(root) { same(sidebarBackground(root), separateSidebar(root)) }
            #expect(same(sidebarBackground(root), separateSidebar(root)))

            load(outlined(["sidebarSurface": .string("same")]))
            await settle(root) { same(sidebarBackground(root), mainPaneBackground(root)) }
            #expect(same(sidebarBackground(root), mainPaneBackground(root)))

            // Removing the key from the file returns to the default.
            load(outlined(["sidebarSurface": .string("separate")]))
            await settle(root) { same(sidebarBackground(root), separateSidebar(root)) }
            load(outlined())
            await settle(root) { same(sidebarBackground(root), mainPaneBackground(root)) }
            #expect(same(sidebarBackground(root), mainPaneBackground(root)))
        }

        @Test func aBadValueKeepsTheDefaultAndSaysWhy() async {
            let saved = DesignSettingsHeld.Snapshot.take()
            defer { load(.object([:])); MainPaneGutterSuites.pinsCornerFlushOff(false); saved.restore() }
            let diagnostics = load(outlined(["sidebarSurface": .string("purple")]))
            #expect(diagnostics.contains { $0.path == "appearance.sidebarSurface" && $0.kind == .invalidValue })
            let (window, root) = openRoot()
            defer { window.close() }
            await settle(root) { same(sidebarBackground(root), mainPaneBackground(root)) }
            #expect(same(sidebarBackground(root), mainPaneBackground(root)))
        }

        /// With `appearance.borders` none no line parts the sidebar from the main pane, and the
        /// shared surface still draws the pane's own color there (Lawrence 2026-10-19: "it should
        /// just have a border on the sidebar, not a different color"; no faint tonal step).
        @Test func withNoLinesTheSidebarStillDrawsTheMainPanesSurface() async {
            let saved = DesignSettingsHeld.Snapshot.take()
            defer { load(.object([:])); MainPaneGutterSuites.pinsCornerFlushOff(false); saved.restore() }
            load(appearance(["borders": .string("none")]))
            let (window, root) = openRoot()
            defer { window.close() }
            let pane = root.themeTokens.surfaceBackground.withAlpha(1)
            await settle(root) { same(sidebarBackground(root), pane) }
            #expect(same(sidebarBackground(root), pane), "the sidebar is \(sidebarBackground(root)), the pane \(pane)")
            #expect(same(mainPaneBackground(root), pane))
        }

        /// The default inside the curved main pane: the sidebar is the pane's color, and the rounded
        /// shell parts it from the content card by tone, not a straight line (`ChromeStyle.shell`
        /// leaves `sidebar.border` off since #76900).
        @Test func byDefaultTheSidebarIsThePanesColorWithNoEdgeLine() async {
            let saved = DesignSettingsHeld.Snapshot.take()
            load(.object([:]))
            defer { MainPaneGutterSuites.pinsCornerFlushOff(false); saved.restore() }
            let (window, root) = openRoot()
            defer { window.close() }
            let pane = root.themeTokens.surfaceBackground.withAlpha(1)
            await settle(root) { same(sidebarBackground(root), pane) }
            #expect(same(sidebarBackground(root), pane), "the sidebar is \(sidebarBackground(root)), the pane \(pane)")
            #expect(Metrics.sidebarBorderWidth == 0, "the shell sidebar draws an edge line of \(Metrics.sidebarBorderWidth) pt")
            #expect(same(mainPaneBackground(root), pane))
        }

        /// Cards draw no pane outline; the shared surface still draws the pane's color beside them.
        @Test func withoutPaneOutlinesTheSidebarStillDrawsThePanesColor() async {
            let saved = DesignSettingsHeld.Snapshot.take()
            defer { load(.object([:])); MainPaneGutterSuites.pinsCornerFlushOff(false); saved.restore() }
            load(.object(["layout": .object(["paneSeparation": .string("cards")])]))
            let (window, root) = openRoot()
            defer { window.close() }
            let pane = root.themeTokens.surfaceBackground.withAlpha(1)
            await settle(root) { same(sidebarBackground(root), pane) }
            #expect(same(sidebarBackground(root), pane), "the sidebar is \(sidebarBackground(root)), the pane \(pane)")
            #expect(same(mainPaneBackground(root), pane))
        }

        /// Every window style draws the sidebar on the window's color under the chrome (no shade of its own; `flat`
        /// and `classic` with a hairline on its edge; `shell` and `connected-tab-sheet` without a straight sidebar line).
        /// Classic's sidebar then paints its own chrome tone over it, one quiet step darker than the window
        /// (`ThemeTokens.chromeStripTone`), from the surface backgrounds the settings give the window's scope.
        @Test(arguments: ChromeStyle.allCases)
        func everyWindowStyleDrawsTheSidebarOnItsSurface(style: ChromeStyle) async {
            let saved = DesignSettingsHeld.Snapshot.take()
            let savedBackgrounds = ThemeScope.app.surfaceBackgrounds
            defer {
                load(.object([:])); MainPaneGutterSuites.pinsCornerFlushOff(false); saved.restore()
                ThemeScope.app.setSurfaceBackgrounds(savedBackgrounds)
            }
            load(appearance(["chromeStyle": .string(style.rawValue)]))
            // The app's settings path (`TerminalThemeSetting`) hands the window's scope the file's surface backgrounds.
            let file = CmuxConfigSnapshot.parse(.object(["appearance": .object(["chromeStyle": .string(style.rawValue)])]),
                                                validDensities: SettingsApplier.validDensities, validMetrics: SettingsApplier.validMetrics)
            #expect(file.surfaceBackgrounds.toned(by: file.chromeStyle).stripTone == style.stripTone)
            ThemeScope.app.setSurfaceBackgrounds(file.surfaceBackgrounds.toned(by: file.chromeStyle))
            let (window, root) = openRoot()
            defer { window.close() }
            let surface = root.themeTokens.surfaceBackground.withAlpha(1)
            await settle(root) { same(sidebarBackground(root), surface) }
            #expect(same(sidebarBackground(root), surface), "\(style): the sidebar is \(sidebarBackground(root)), the window \(surface)")
            root.sidebar.applySurfaceFill()
            let painted = root.sidebar.subviews.compactMap { $0.layer?.backgroundColor }
                .compactMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) }
                .map { ThemeRGB(red: Double($0.redComponent), green: Double($0.greenComponent), blue: Double($0.blueComponent)) }
            if style.stripTone {
                let tone = root.themeTokens.chromeStripTone
                #expect(painted.contains { same($0, tone) }, "\(style): the sidebar paints \(painted), not its tone \(tone)")
                #expect(tone.oklch.lightness < surface.oklch.lightness, "\(style): the sidebar tone is not darker than the window")
            } else {
                let tone = root.themeTokens.chromeStripTone
                #expect(!painted.contains { same($0, tone) }, "\(style) paints Classic's chrome tone")
            }
            if style == .flat || style == .classic {
                #expect(Metrics.sidebarBorderWidth > 0, "\(style): the sidebar shows no edge line")
                #expect(Metrics.sidebarBorderWidth <= 1, "\(style): the sidebar line is \(Metrics.sidebarBorderWidth) pt, not a hairline")
            } else {
                #expect(Metrics.sidebarBorderWidth == 0, "\(style) shows a sidebar line")
            }
        }
    }
}
