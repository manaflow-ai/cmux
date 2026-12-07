import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxTheme
import CmuxNextDesignTestSupport
import Testing

/// cg-design-judge's sidebar Thunderdome (2026-10-14, cx-7yywz): the solid pastel group bands are the
/// loudest thing in the sidebar and look the same in Latte and Apple Light. Leo: group colors come
/// from the theme. Debug Settings offers quieter headers (`sidebar.groupHeader`: the name and the
/// group's color line, the name tinted, or a faint wash), and the group palette (`sidebar.groupPalette`) offers the
/// theme's colors; the band and pure glass stay the default (`GroupPaletteDefaultTests`).
@MainActor @Suite(.designSettingsHeld, .serialized) struct GroupHeaderThemeLookTests {
    typealias Fixture = GroupPaletteDefaultTests

    /// Catppuccin Latte's terminal palette.
    static func latte() throws -> ThemeScope {
        try Fixture.room("Catppuccin Latte", background: 0xEFF1F5, foreground: 0x4C4F69,
                         palette: [0x5C5F77, 0xD20F39, 0x40A02B, 0xDF8E1D, 0x1E66F5, 0xEA76CB, 0x179299, 0xACB0BE])
    }

    /// Apple System Colors (light)'s terminal palette.
    static func appleLight() throws -> ThemeScope {
        try Fixture.room("Apple System Colors", background: 0xFFFFFF, foreground: 0x000000,
                         palette: [0x1A1A1A, 0xCC372E, 0x26A439, 0xCDAC08, 0x0869CB, 0x9647BF, 0x479EC2, 0x98989D])
    }

    /// Runs `body` with the Debug Settings header look and the group palette set, then clears them. The store is
    /// active without a file, so nothing is written.
    static func withLook(_ style: SidebarGroupHeaderStyle, _ palette: GroupPalette, _ body: () throws -> Void) throws {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let key = SidebarGroupHeaderStyle.tunable.key, before = DesignSettings.shared.sidebarSections.groupPalette
        defer {
            TunableStore.shared.set(key, nil)
            DesignSettings.shared.sidebarSections.groupPalette = before
        }
        try #require(TunableStore.shared.set(key, style.tunableValue) == style.tunableValue, "the header look takes the override")
        DesignSettings.shared.sidebarSections.groupPalette = palette
        try body()
    }

    /// The sidebar with one group per color of `Fixture.order`, drawn in `scope`.
    static func headers(in scope: ThemeScope) throws -> (SidebarView, [(GroupHeaderRowView, GroupColor)]) {
        let (sidebar, ids) = try Fixture.sidebar(Fixture.order)
        scope.root(sidebar)
        sidebar.list.reload(animated: false)
        sidebar.layoutSubtreeIfNeeded()
        let headers = try zip(ids, Fixture.order).map { id, color in
            let header = try #require(sidebar.list.rowViews[.group(id)] as? GroupHeaderRowView)
            header.layoutSubtreeIfNeeded()
            header.updateLayer()
            return (header, color)
        }
        return (sidebar, headers)
    }

    static func ink(_ color: NSColor?) throws -> ThemeRGB { try Fixture.rgb(color?.cgColor) }

    @Test func theThemesColorsDrawTheGroupsAndDifferBetweenLatteAndAppleLight() throws {
        try Self.withLook(.line, .theme) {
            var drawnRed: [ThemeRGB] = []
            for (name, scope) in [("Latte", try Self.latte()), ("Apple Light", try Self.appleLight())] {
                let (sidebar, headers) = try Self.headers(in: scope)
                for (header, color) in headers {
                    let want = try #require(color.themeRGB(scope.tokens))
                    let dot = try Fixture.rgb(header.dot.backgroundColor)
                    #expect(Fixture.same(dot, want), "\(name) \(color) dot: \(dot), want the theme's \(want)")
                    if color == .red { drawnRed.append(dot) }
                }
                let lines = Fixture.views(GroupLineView.self, in: sidebar)
                #expect(!lines.isEmpty, "\(name): no members' line")
                for line in lines {
                    line.updateLayer()
                    let drawn = try Fixture.rgb(line.railShape.fillColor)
                    let want = try #require(line.color.token.themeRGB(scope.tokens))
                    #expect(Fixture.same(drawn, want), "\(name) \(line.color.token) line: \(drawn), want the theme's \(want)")
                }
            }
            #expect(drawnRed.count == 2 && !Fixture.same(drawnRed[0], drawnRed[1]), "red reads the same in Latte and Apple Light")
        }
    }

    /// Every look keeps a visible background (Lawrence 2026-11-05: "groups must always have a visible bg color"): the
    /// quiet looks draw the faint wash behind the name, with the color dot where the line starts.
    @Test(arguments: [SidebarGroupHeaderStyle.line, .tinted])
    func aQuietHeaderDrawsAVisibleWashTheNameAndTheColorLine(_ style: SidebarGroupHeaderStyle) throws {
        try Self.withLook(style, .theme) {
            let scope = try Self.latte()
            let (_, headers) = try Self.headers(in: scope)
            let sidebar = scope.tokens.sidebarBackground.withAlpha(1)
            for (header, color) in headers {
                #expect(!header.pill.isHidden, "\(style) \(color): the header draws no background")
                #expect(!header.dot.isHidden, "\(style) \(color): no color dot where the line starts")
                let background = GroupBackground(tint: .palette(color), strength: .wash, glass: scope.tokens.backgroundOpacity < 1,
                                                  palette: .theme, tokens: scope.tokens)
                #expect(background.shown.contrast(with: sidebar) >= GroupBackground.minimumVisibleContrast - 0.01,
                        "\(style) \(color): the background is not visible against the sidebar")
                let group = try #require(color.themeRGB(scope.tokens))
                let name = try Self.ink(header.name.textColor)
                // A tinted name keeps text contrast on the wash: the group's color, darkened as far as 4.5:1 needs.
                let tinted = ThemeTokens.readable(group, over: background.shown, minimum: ThemeTokens.minimumTextContrast)
                let want = style == .tinted ? tinted : background.ink
                #expect(Fixture.same(name, want), "\(style) \(color) name: \(name), want \(want)")
            }
        }
    }

    @Test func theWashIsAFaintTintBehindAPrimaryName() throws {
        try Self.withLook(.wash, .theme) {
            let scope = try Self.appleLight()
            let (_, headers) = try Self.headers(in: scope)
            let background = scope.tokens.sidebarBackground.withAlpha(1)
            for (header, color) in headers {
                #expect(!header.pill.isHidden && !header.dot.isHidden, "\(color): no wash or no color dot")
                let fill = try Fixture.rgb(header.pill.backgroundColor)
                #expect(!Fixture.same(fill, background), "\(color): the wash is not tinted")
                #expect(fill.contrast(with: background) < 1.3, "\(color): the wash is \(fill.contrast(with: background)):1 against the sidebar, not faint")
                #expect(fill.contrast(with: background) >= GroupBackground.minimumVisibleContrast - 0.01,
                        "\(color): the wash is \(fill.contrast(with: background)):1 against the sidebar, not visible")
                #expect(Fixture.same(try Self.ink(header.name.textColor), scope.tokens.textPrimary), "\(color): the name is not primary ink")
            }
        }
    }

    /// Router review F2: under the Wallpaper palette, a new desktop picture's color repaints a header already drawn, with
    /// no other event (`DesignSettings.groupWallpaperTint` is read under the header's observation): the solid bar's color
    /// follows the new picture after one turn of the run loop, with no paint call from the test.
    @Test func aNewWallpaperColorRepaintsTheHeaders() throws {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let glassKey = SidebarGroupGlass.tunable.key, before = DesignSettings.shared.sidebarSections.groupPalette
        defer {
            TunableStore.shared.set(glassKey, nil)
            DesignSettings.shared.sidebarSections.groupPalette = before
            DesignSettings.shared.groupWallpaperTint = nil
        }
        try #require(TunableStore.shared.set(glassKey, SidebarGroupGlass.solid.tunableValue) == SidebarGroupGlass.solid.tunableValue)
        DesignSettings.shared.sidebarSections.groupPalette = .wallpaper
        DesignSettings.shared.groupWallpaperTint = WallpaperTint(red: 0.15, green: 0.3, blue: 0.75)
        let (sidebar, headers) = try Self.headers(in: Self.latte())
        defer { sidebar.window?.close() }
        let header = try #require(headers.first { $0.1 == .red }?.0)
        let fromBlue = try Fixture.rgb(header.pill.backgroundColor)
        DesignSettings.shared.groupWallpaperTint = WallpaperTint(red: 0.8, green: 0.2, blue: 0.15)
        var now = fromBlue
        for _ in 0 ..< 40 where now == fromBlue {
            // The observation's repaint is a main-actor task: the run loop drains the main queue.
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            header.displayIfNeeded()
            now = try Fixture.rgb(header.pill.backgroundColor)
        }
        #expect(now != fromBlue, "the header still draws the old picture's color \(fromBlue)")
    }
}
