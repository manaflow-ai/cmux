import AppKit
import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// `appearance.themeFile` (Leo, 2026-11-04: "Linux ricing and the whole dot file situation"): a
/// look in `~/.config/cmux/themes/<name>.json` applies over cmux-next.json, live as the file is
/// saved, through the schema's own checks, with its text kept at 4.5:1 contrast.
@MainActor @Suite(.serialized, .closesItsWindows) struct ThemeFileTests {
    static let accent = ["appearance", "accent"]
    static let borders = ["appearance", "borders"]
    static let edits = ["appearance", "themeEdits"]

    static func overlay(_ text: String, base: JSONValue = .object([:])) -> ThemeFileOverlay {
        ThemeFileOverlay(name: "tokyo", source: .success(text), base: base)
    }

    @Test func aThemeFileSetsLookSettingsNestedOrDotted() {
        let overlay = Self.overlay(#"{ "appearance": { "accent": "blue" }, "appearance.borders": "none" } // a look"#)
        #expect(overlay.isLoaded)
        #expect(overlay.diagnostics.isEmpty)
        let root = overlay.applied(to: .object(["appearance": .object(["accent": "red", "density": "compact"])]))
        #expect(root.value(at: Self.accent) == "blue")
        #expect(root.value(at: Self.borders) == "none")
        #expect(root.value(at: ["appearance", "density"]) == "compact")
    }

    @Test func aRefusedValueIsDroppedAndNamesTheFileAndKey() throws {
        let overlay = Self.overlay(#"{ "appearance": { "accent": "purple", "borders": "none" }, "terminal.term": "xterm", "nope": 1 }"#)
        #expect(overlay.values.map(\.path) == [Self.borders])
        let accent = try #require(overlay.diagnostics.first { $0.path == "appearance.accent" })
        #expect(accent.file == "themes/tokyo.json")
        #expect(accent.value == #""purple""#)
        #expect(accent.message.hasPrefix("expected one of"))
        #expect(overlay.diagnostics.contains { $0.path == "terminal.term" && $0.message == "a theme file sets only look settings" })
        #expect(overlay.diagnostics.contains { $0.path == "nope" && $0.message == "not a cmux setting" })
        // The toast names the theme file, not cmux-next.json.
        var notices = SettingsDiagnosticNotices()
        let update = notices.update(overlay.diagnostics, file: .object([:]))
        let notice = try #require(update.announce.first { $0.path == "appearance.accent" })
        let message = SettingsDiagnosticStrings.message(notice, valueLimit: 80)
        #expect(message.hasPrefix("themes/tokyo.json: appearance.accent = \"purple\" was ignored"))
    }

    @Test func aMissingOrBrokenFileIsReportedAtTheSetting() throws {
        let missing = ThemeFileOverlay(name: "gone", source: nil, base: .object([:]))
        #expect(!missing.isLoaded)
        #expect(missing.diagnostics.map(\.path) == ["appearance.themeFile"])
        #expect(missing.diagnostics.first?.file == nil)
        let broken = Self.overlay("{ not json")
        #expect(!broken.isLoaded)
        #expect(broken.isUnparsable)
        let problem = try #require(broken.diagnostics.first)
        #expect(problem.kind == .unreadableFile && problem.file == "themes/tokyo.json")
        // The toast words it as cmux-next.json's, with the theme file's name.
        let notice = SettingsDiagnosticNotices.Notice(kind: problem.kind, path: problem.path, value: nil, message: problem.message, file: problem.file)
        #expect(SettingsDiagnosticStrings.message(notice, valueLimit: 80).hasPrefix("themes/tokyo.json could not be read ("))
    }

    @Test func colorsEditTheTerminalThemeTheFileNamesAndKeepOtherEdits() {
        let base = JSONValue.object(["appearance": .object(["themeEdits": .object(["Nord/background": "#2e3440"])])])
        let overlay = Self.overlay(##"{ "appearance.theme": "Rose Pine", "colors": { "background": "#191724", "foreground": "#e0def4", "palette": ["#26233a"] } }"##, base: base)
        #expect(overlay.diagnostics.isEmpty)
        let root = overlay.applied(to: base)
        #expect(root.value(at: Self.edits) == .object([
            "Nord/background": "#2e3440", "Rose Pine/background": "#191724", "Rose Pine/foreground": "#e0def4", "Rose Pine/0": "#26233a",
        ]))
        #expect(CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).diagnostics.isEmpty)
    }

    /// One look for both appearances: a `light` and a `dark` half paint only their side, over the plain colors.
    @Test func lightAndDarkHalvesPaintOnlyTheirSideOfTheThemePair() {
        let overlay = Self.overlay(##"""
        { "appearance.theme": "light:Rose Pine Dawn,dark:Rose Pine",
          "colors": { "accent": "#907aa9", "foreground": "#575279",
                      "light": { "background": "#faf4ed", "palette": ["#f2e9e1"] },
                      "dark": { "background": "#191724", "foreground": "#e0def4" } } }
        """##)
        #expect(overlay.diagnostics.isEmpty)
        #expect(overlay.applied(to: .object([:])).value(at: Self.edits) == .object([
            "Rose Pine Dawn/accent": "#907aa9", "Rose Pine Dawn/foreground": "#575279",
            "Rose Pine Dawn/background": "#faf4ed", "Rose Pine Dawn/0": "#f2e9e1",
            "Rose Pine/accent": "#907aa9", "Rose Pine/foreground": "#e0def4", "Rose Pine/background": "#191724",
        ]))
    }

    /// One theme for both appearances has no sides: its halves are refused, the plain colors still apply, and a
    /// half holds no half of its own.
    @Test func halvesNeedALightDarkPairAndHoldNoHalves() {
        let single = Self.overlay(##"{ "appearance.theme": "Nord", "colors": { "accent": "#88c0d0", "light": { "accent": "#5e81ac" }, "dark": { "accent": "#81a1c1" } } }"##)
        #expect(single.diagnostics.map(\.path) == ["colors.light", "colors.dark"])
        #expect(single.diagnostics.allSatisfy { $0.message == ThemeFileOverlay.halfNeedsPair })
        #expect(single.applied(to: .object([:])).value(at: Self.edits) == .object(["Nord/accent": "#88c0d0"]))
        let nested = Self.overlay(##"{ "appearance.theme": "light:Rose Pine Dawn,dark:Rose Pine", "colors": { "light": { "dark": {}, "accent": "blue" }, "dark": "#000000" } }"##)
        #expect(nested.diagnostics.map(\.path).sorted() == ["colors.dark", "colors.light.accent", "colors.light.dark"])
    }

    @Test func aGhosttyBlockIsReadAsAGhosttyThemeFile() {
        let overlay = Self.overlay(#"{ "appearance.theme": "Nord", "ghostty": ["background = #2e3440", "foreground = #d8dee9", "palette = 4=#81a1c1"] }"#)
        let edits = overlay.applied(to: .object([:])).value(at: Self.edits)
        #expect(edits?["Nord/background"] == "#2e3440")
        #expect(edits?["Nord/4"] == "#81a1c1")
        #expect(Self.overlay(#"{ "ghostty": "background = #2e3440" }"#).diagnostics.map(\.path) == ["ghostty"])
    }

    /// The contrast guard: text under 4.5:1 is never painted as written.
    @Test func lowContrastTextIsCorrectedAndSettingsSaysSo() throws {
        let overlay = Self.overlay(##"{ "appearance.theme": "Nord", "colors": { "background": "#222222", "foreground": "#333333" } }"##)
        #expect(overlay.corrected == ["foreground"])
        let notice = try #require(overlay.diagnostics.first)
        #expect(notice.kind == .correctedValue)
        #expect(notice.path == "appearance.themeFile")
        #expect(!SettingsDiagnosticNotices.announces(notice.kind))
        let foreground = try #require(overlay.applied(to: .object([:])).value(at: Self.edits)?["Nord/foreground"]?.stringValue)
        let ratio = try #require(ThemeRGB(cssHex: foreground)).contrast(with: try #require(ThemeRGB(cssHex: "#222222")))
        #expect(ratio >= AppTheme.textMinimum)
        #expect(Self.overlay(##"{ "appearance.theme": "Nord", "colors": { "background": "#222222", "foreground": "#eeeeee" } }"##).corrected.isEmpty)
    }

    /// `cmux theme export --save NAME --use` copies the settings' own edits: text they already
    /// show under 4.5:1 stays as it is, so the generated file changes nothing.
    @Test func textTheSettingsAlreadyShowIsNotCorrected() {
        let edits: JSONValue = .object(["Nord/background": "#222222", "Nord/foreground": "#333333"])
        let base: JSONValue = .object(["appearance": .object(["theme": "Nord", "themeEdits": edits])])
        let overlay = Self.overlay(##"{ "appearance.theme": "Nord", "appearance.themeEdits": { "Nord/background": "#222222", "Nord/foreground": "#333333" } }"##, base: base)
        #expect(overlay.corrected.isEmpty)
        #expect(overlay.diagnostics.isEmpty)
        #expect(overlay.applied(to: base) == base)
    }

    /// The copy-paste example in skills/cmux-customization/SKILL.md ("Rice cmux") applies whole.
    @Test func theSkillExampleAppliesWithNoRefusals() {
        let overlay = Self.overlay(#"""
        {
          "appearance.theme": "TokyoNight",
          "appearance.appTheme": "TokyoNight",
          "appearance.accent": "magenta",
          "appearance.background": "none",
          "appearance.backgroundOpacity": 0.85,
          "appearance.borders": "none",
          "appearance.glassTransparency": 0.6,
          "ui.animationSpeed": "fast",
          "colors": { "background": "#16161e", "foreground": "#c0caf5", "accent": "#bb9af7" },
        }
        """#)
        #expect(overlay.isLoaded)
        #expect(overlay.diagnostics.isEmpty)
        #expect(overlay.values.count == 9)
        let root = overlay.applied(to: .object([:]))
        #expect(CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).diagnostics.isEmpty)
    }

    /// Fonts and the sidebar's shape are part of a look (goal theme-live-reload: "changes the sidebar,
    /// fonts, wallpaper and pane background").
    @Test func aThemeFileSetsTheTerminalFontAndTheSidebarShape() {
        let overlay = Self.overlay(#"{ "terminal.fontFamily": "Menlo", "terminal.fontSize": 14, "sidebar.border": true, "sidebar.sectionLook": "card", "sidebar.showChats": false }"#)
        #expect(overlay.values.map { $0.path.joined(separator: ".") } == ["sidebar.border", "sidebar.sectionLook", "terminal.fontFamily", "terminal.fontSize"])
        #expect(overlay.diagnostics.map(\.path) == ["sidebar.showChats"])
    }

    /// The sidebar's rows are part of a look too (density, text size, status icons, grouping and the row's own
    /// elements), so one file restyles the sidebar; a per-kind row override and what the sidebar holds stay out.
    /// cmux-config's `a_theme_file_sets_how_the_sidebar_rows_draw` checks the same file.
    @Test func aThemeFileSetsHowTheSidebarRowsDraw() {
        let overlay = Self.overlay(#"""
            { "sidebar.density": "compact", "sidebar.textSize": "large", "sidebar.detailedStatusIcons": true,
              "sidebar.showColors": false, "sidebar.groupBy": "none", "workspaceColors.indicatorStyle": "dot",
              "sidebar.workspaceRow.icon": false, "sidebar.workspaceRow.working": true,
              "sidebar.workspaceRow.secondLineOrder": ["branch"],
              "sidebar.workspaceRow.agent.icon": true, "sidebar.showChats": false }
            """#)
        #expect(Set(overlay.values.map { $0.path.joined(separator: ".") }) == [
            "sidebar.density", "sidebar.detailedStatusIcons", "sidebar.groupBy", "sidebar.showColors", "sidebar.textSize",
            "sidebar.workspaceRow.icon", "sidebar.workspaceRow.secondLineOrder", "sidebar.workspaceRow.working",
            "workspaceColors.indicatorStyle",
        ])
        #expect(Set(overlay.diagnostics.map(\.path)) == ["sidebar.showChats", "sidebar.workspaceRow.agent.icon"])
    }

    /// Leo, 2026-11-18: "you guys should be customizing the tabs/sidebars a lot deeper too. prob likewise the
    /// session info and the top right buttons as well". A theme sets the toolbar's buttons, Session Info, the
    /// sidebar's buttons and pane corners, not only colors.
    @Test func aThemeFileSetsTheTopRightButtonsSessionInfoAndSidebarButtons() {
        let overlay = Self.overlay(#"""
        { "tabs.toolbarButtons": ["file.open"], "window.titlebarButtons": "always", "sidebar.showSearchButton": false,
          "agentPane.display.sessionInfo.placement": "overlay", "agentPane.display.font.size": 12, "layout.paneCornerRadius": 2 }
        """#)
        #expect(overlay.diagnostics.isEmpty)
        #expect(overlay.values.map { $0.path.joined(separator: ".") } == [
            "agentPane.display.font.size", "agentPane.display.sessionInfo.placement", "layout.paneCornerRadius",
            "sidebar.showSearchButton", "tabs.toolbarButtons", "window.titlebarButtons",
        ])
    }

    /// A theme's own density shapes its tabs (the blockiness of horizontal and sidebar tabs) and sizes the
    /// sidebar: a built-in with the playground's tokens over it, clamped, with unknown tokens refused.
    @Test func aThemeFileCarriesItsOwnDensity() throws {
        let overlay = Self.overlay(#"""
        { "name": "Arcade", "appearance.density": "compact",
          "density": { "tokens": { "tabCornerRadius": 2, "sidebarCornerRadius": 99, "sidebarWidth": 250, "nope": 1, "omnibarCornerRadius": 20 }, "spacing": 0.9 } }
        """#)
        let density = try #require(overlay.density)
        #expect(density.id == "theme-arcade")
        #expect(density.name == "Arcade")
        #expect(density.basedOn == "compact")
        #expect(density.tokens["tabCornerRadius"] == 2)
        #expect(density.tokens["sidebarCornerRadius"] == 20)
        #expect(density.tokens["sidebarWidth"] == 250)
        #expect(density.tokens["nope"] == nil)
        #expect(abs(density.spacing - 0.9) < 0.0001)
        // Themes made with the playground's old address bar corner still load without a complaint; nothing draws it.
        #expect(overlay.diagnostics.map(\.path) == ["density.tokens.nope"])
        // The rest of compact's tokens stay: only what the file names changes.
        #expect(density.tokens["sidebarRowHeight"] == DensityPreset.compact.tokens.tokens["sidebarRowHeight"])
        #expect(Self.overlay(#"{ "density": { "basedOn": "huge" } }"#).density == nil)
        #expect(Self.overlay(#"{ "density": { "basedOn": "huge" } }"#).diagnostics.map(\.path) == ["density.basedOn"])
        // A managed density keeps the theme's from applying.
        #expect(overlay.density(under: ["appearance.density"]) == nil)
        #expect(overlay.density(under: ["appearance.accent"]) == density)
    }

    /// The loaded file's density is the one in use, over cmux-next.json's; its row says the theme file sets it.
    @Test func theActiveFilesDensityIsTheOneInUse() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(#"{ "name": "Blocky", "density": { "basedOn": "cozy", "tokens": { "tabCornerRadius": 0 } } }"#, theme: "blocky")
        let settings = try Self.controller(home, config: #"{ "appearance": { "density": "spacious", "themeFile": "blocky" } }"#)
        await settings.reload()
        #expect(settings.snapshot.selectedDensity.id == "theme-blocky")
        #expect(settings.snapshot.selectedDensity.tokens["tabCornerRadius"] == 0)
        let note = try #require(settings.diagnostics.first { $0.path == "appearance.density" })
        #expect(note.kind == .setByThemeFile)
        // Previewing a density row shows that density over the file's.
        let row = try #require(SettingsSchema.descriptor(for: DensitySetting.configPath))
        #expect(settings.preview(row, "compact"))
        #expect(settings.applied.selectedDensity.id == "compact")
        settings.endPreview()
        #expect(settings.applied.selectedDensity.id == "theme-blocky")
    }

    /// A density the person chose over the file (an exception, #44894) applies instead of the file's own.
    @Test func thePersonsOwnDensityOverTheFileWins() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(#"{ "density": { "tokens": { "tabCornerRadius": 0 } } }"#, theme: "blocky")
        let settings = try Self.controller(home, config: #"""
        { "appearance": { "density": "spacious", "themeFile": "blocky", "themeFileExceptions": ["appearance.density"] } }
        """#)
        await settings.reload()
        #expect(settings.snapshot.selectedDensity.id == "spacious")
    }

    /// A picture beside the theme file travels with it: a relative path resolves against the themes
    /// folder, `~` against home, and an absolute one is kept.
    @Test func aRelativePictureResolvesAgainstTheThemesFolder() throws {
        let folder = URL(fileURLWithPath: "/tmp/cmux-config/themes", isDirectory: true)
        func background(_ value: String, folder: URL? = folder) -> JSONValue? {
            ThemeFileOverlay(name: "harbor", source: .success(#"{ "appearance.background": "\#(value)" }"#), base: .object([:]), folder: folder)
                .applied(to: .object([:])).value(at: BackdropSelectionSetting.configPath)
        }
        #expect(background("file:harbor.jpg") == "file:/tmp/cmux-config/themes/harbor.jpg")
        #expect(background("folder:walls/") == "folder:/tmp/cmux-config/themes/walls")
        #expect(background("file:../shared/sea.png") == "file:/tmp/cmux-config/shared/sea.png")
        // The Rust settings core expands ~ from HOME, including the fleet's isolated test home.
        // Foundation's tilde expansion can instead return the macOS account's home directory.
        let home = try #require(ProcessInfo.processInfo.environment["HOME"])
        let picture = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Pictures/sea.png").standardized.path
        #expect(background("file:~/Pictures/sea.png") == .string("file:" + picture))
        #expect(background("file:/Users/me/sea.png") == "file:/Users/me/sea.png")
        #expect(background("velde-small-ship-storm") == "velde-small-ship-storm")
        // With no folder a relative picture stays relative, which the schema refuses.
        #expect(background("file:harbor.jpg", folder: nil) == nil)
    }

    /// The theme files cmux ships (Resources/theme-files) apply whole, and the example covers each
    /// primitive the goal names: the sidebar, a font, the wallpaper and the pane background.
    @Test func theShippedThemeFilesApplyWithNoRefusals() throws {
        let folder = SettingsSchemaExportTests.repoRoot.appending(path: "Resources/theme-files", directoryHint: .isDirectory)
        let home = try Home()
        let names = ThemeFileSetting.names(configDirectory: home.url, bundled: folder)
        for look in ["harbor", "classic-desktop", "phosphor", "claude-desktop", "charcoal", "teal", "moss", "meadow", "lily-pond",
                     "minimal-sessions", "miku", "sakura", "sakura-yoru", "sumi", "frutiger-aero-2027", "one-bit", "earthly-delights"] { #expect(names.contains(look), "\(look)") }
        for name in names {
            let source = try #require(ThemeFileOverlay.source(named: name, configDirectory: home.url, bundled: folder))
            let overlay = ThemeFileOverlay(name: name, source: source, base: .object([:]), folder: home.themes)
            #expect(overlay.isLoaded, "\(name)")
            #expect(overlay.diagnostics.isEmpty, "\(name): \(overlay.diagnostics.map(\.message))")
            let root = overlay.applied(to: .object([:]))
            let parsed = CmuxConfigSnapshot.parse(root, validDensities: SettingsApplier.validDensities, validMetrics: SettingsApplier.validMetrics)
            #expect(parsed.diagnostics.isEmpty, "\(name): \(parsed.diagnostics.map(\.message))")
            // A shipped file names no picture of its own: it would resolve in the user's folder.
            let background = root.value(at: BackdropSelectionSetting.configPath)?.stringValue ?? ""
            #expect(!background.hasPrefix("file:") && !background.hasPrefix("folder:"), "\(name)")
        }
        let harbor = try #require(ThemeFileOverlay.source(named: "harbor", configDirectory: home.url, bundled: folder))
        let keys = Set(ThemeFileOverlay(name: "harbor", source: harbor, base: .object([:])).values.map { $0.path.joined(separator: ".") })
        #expect(keys.contains("appearance.surfaces.sidebar.color"))
        #expect(keys.contains("terminal.fontFamily"))
        #expect(keys.contains("appearance.background"))
        #expect(keys.contains("appearance.surfaces.terminal.color"))
        // The user's file of the same name wins over the shipped one.
        try home.write(#"{ "appearance.accent": "red" }"#, theme: "harbor")
        #expect(try ThemeFileOverlay.source(named: "harbor", configDirectory: home.url, bundled: folder)?.get() == #"{ "appearance.accent": "red" }"#)
        #expect(ThemeFileSetting.names(configDirectory: home.url, bundled: folder).filter { $0 == "harbor" }.count == 1)
    }

    @Test func theSettingTakesAPlainNameOnly() throws {
        let descriptor = try #require(SettingsSchema.descriptor(for: ThemeFileSetting.configPath))
        #expect(descriptor.accepts("tokyo night"))
        for bad in ["", "../x", "a/b", ".hidden", "tokyo.json", " tokyo"] { #expect(!descriptor.accepts(.string(bad)), "\(bad)") }
        #expect(SettingsSchema.agentSettableKeys.contains("appearance.themeFile"))
    }

    // MARK: - Live

    final class Home {
        let url: URL
        var config: URL { url.appending(path: "cmux-next.json") }
        var themes: URL { url.appending(path: "themes") }
        init() throws {
            url = FileManager.default.temporaryDirectory.appending(path: "cn-theme-file-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: url.appending(path: "themes"), withIntermediateDirectories: true)
        }
        func write(_ text: String, theme name: String) throws {
            try Data(text.utf8).write(to: themes.appending(path: "\(name).json"), options: .atomic)
        }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    static func controller(_ home: Home, config: String, design: DesignSettings = DesignSettings()) throws -> SettingsController {
        try Data(config.utf8).write(to: home.config)
        return SettingsController(writer: TestSettingsWriter(), registry: .standard(), design: design, fileURL: home.config,
                                  managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
    }

    /// Waits until `ready` holds, at most 5 s. Returns whether it did. Every wait here is on the
    /// thing it waits for: a watcher reload takes as long as the machine needs, so a fixed sleep
    /// would pass on an idle machine and fail on a loaded one.
    static func waitUntil(_ ready: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    /// Waits until `settings` shows `accent`, at most 5 s. Returns whether it did.
    static func waitForAccent(_ accent: ThemeAccent, in settings: SettingsController) async -> Bool {
        await waitUntil { settings.snapshot.accent == accent }
    }

    @Test func explicitFollowTerminalSurvivesReloadOverAThemeFilesAppTheme() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(#"{ "appearance.appTheme": "Rose Pine" }"#, theme: "tokyo")
        let settings = try Self.controller(home, config: #"{ "appearance": { "theme": "Nord", "themeFile": "tokyo" } }"#)
        await settings.reload()
        let terminal = try #require(SettingsSchema.descriptor(for: ["appearance", "theme"]))
        let app = try #require(SettingsSchema.descriptor(for: ["appearance", "appTheme"]))
        #expect(settings.applied.chromeTheme == "Rose Pine")
        #expect(settings.preview([(terminal, JSONValue.string("Dracula")),
                                  (app, JSONValue.string("followTerminal"))]))
        #expect(settings.applied.chromeTheme == nil)
        settings.endPreview()
        #expect(settings.applied.chromeTheme == "Rose Pine")
        try await settings.setSetting(terminal, to: "Dracula", by: .currentRun())
        try await settings.setSetting(app, to: "followTerminal", by: .currentRun())
        await settings.reload()
        #expect(settings.applied.appTheme == "Dracula")
        #expect(settings.applied.chromeTheme == nil)
        // Reset deliberately returns to the theme file; a whole-app pick must not reset.
        try await settings.setSetting(app, to: nil, by: .currentRun())
        await settings.reload()
        #expect(settings.applied.chromeTheme == "Rose Pine")
    }

    @Test func theNamedFileAppliesOverCmuxNextJSONAndListsTheFolder() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(#"{ "appearance": { "accent": "blue", "borders": "none" } }"#, theme: "tokyo")
        try home.write(#"{ "appearance.accent": "red" }"#, theme: "ember")
        let settings = try Self.controller(home, config: #"{ "appearance": { "accent": "green", "themeFile": "tokyo" } }"#)
        await settings.reload()
        #expect(settings.snapshot.accent == .blue)
        #expect(settings.snapshot.borders == BorderMode.none)
        #expect(settings.fileRoot.value(at: Self.accent) == "green")
        #expect(settings.themeFile?.name == "tokyo")
        #expect(settings.themeFileSources.keys.sorted() == ["ember", "tokyo"])
        // Each row the file sets says so, and no toast announces it.
        let note = try #require(settings.diagnostics.first { $0.path == "appearance.accent" })
        #expect(note.kind == .setByThemeFile)
        #expect(note.pageMessage.hasPrefix("themes/tokyo.json: set by the theme file"))

        // Previewing another file shows it whole, and ending the preview restores the active one.
        let descriptor = try #require(SettingsSchema.descriptor(for: ThemeFileSetting.configPath))
        #expect(settings.preview(descriptor, "ember"))
        #expect(settings.applied.accent == .red)
        #expect(settings.applied.borders == BorderMode.default)
        settings.endPreview()
        #expect(settings.applied.accent == .blue)
    }

    /// Hovering a Theme File previews its whole look, the terminal font included (`lookFollowed`); any
    /// other preview (a font size slider's ticks) leaves the font on the loaded settings.
    @Test func aThemeFilePreviewCarriesItsTerminalFont() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(#"{ "terminal.fontFamily": "Menlo", "terminal.fontSize": 15 }"#, theme: "harbor")
        let settings = try Self.controller(home, config: #"{ "terminal": { "fontSize": 12 } }"#)
        await settings.reload()
        let themeFile = try #require(SettingsSchema.descriptor(for: ThemeFileSetting.configPath))
        #expect(settings.preview(themeFile, "harbor"))
        #expect(settings.lookFollowed.terminalFontSize == 15)
        #expect(settings.lookFollowed.terminalFontFamily == "Menlo")
        settings.endPreview()
        #expect(settings.lookFollowed.terminalFontSize == 12)
        let size = try #require(SettingsSchema.descriptor(for: ["terminal", "fontSize"]))
        #expect(settings.preview(size, 20))
        #expect(settings.lookFollowed.terminalFontSize == 12)
        settings.endPreview()
    }

    /// Saving the active theme file re-applies it with no other step; the p50 and max of save to
    /// applied settings are printed (the native half of save-to-pixels).
    @Test func savingTheActiveFileReappliesItLive() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(#"{ "appearance.accent": "blue" }"#, theme: "tokyo")
        let settings = try Self.controller(home, config: #"{ "appearance": { "themeFile": "tokyo" } }"#)
        settings.start()
        defer { settings.stop() }
        #expect(await Self.waitForAccent(.blue, in: settings))
        var samples: [Duration] = []
        for index in 0..<20 {
            let accent: ThemeAccent = index.isMultiple(of: 2) ? .red : .blue
            let start = ContinuousClock.now
            try home.write(#"{ "appearance.accent": "\#(accent.rawValue)" }"#, theme: "tokyo")
            #expect(await Self.waitForAccent(accent, in: settings), "save \(index)")
            samples.append(ContinuousClock.now - start)
        }
        let sorted = samples.sorted()
        print("theme-file save-to-apply: p50 \(sorted[sorted.count / 2]) max \(sorted.last ?? .zero) over \(sorted.count) saves")

        // A file made after the setting names it applies too. The controller must have read the new
        // name before the file is written, or a pass would prove nothing: it would be the plain
        // "the named file applies" case again. So the wait is on the name the controller holds.
        try Data(#"{ "appearance": { "themeFile": "later" } }"#.utf8).write(to: home.config, options: .atomic)
        #expect(await Self.waitUntil { settings.themeFile?.name == "later" }, "cmux-next.json's new themeFile name")
        try home.write(#"{ "appearance.accent": "cyan" }"#, theme: "later")
        #expect(await Self.waitForAccent(.cyan, in: settings))
    }

    /// Theme Studio writes the whole edits map it shows; the theme file's colors never land in
    /// cmux-next.json, so unsetting the file leaves none of them behind.
    @Test func aWriteNeverCopiesTheThemeFilesColorsIntoCmuxNextJSON() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(##"{ "appearance.theme": "Nord", "colors": { "background": "#2e3440" } }"##, theme: "nord")
        let settings = try Self.controller(home, config: ##"{ "appearance": { "theme": "Nord", "themeFile": "nord", "themeEdits": { "Nord/1": "#bf616a" } } }"##)
        await settings.reload()
        let descriptor = try #require(SettingsSchema.descriptor(for: Self.edits))
        var shown = try #require(settings.snapshot.root.value(at: Self.edits)?.objectValue)
        #expect(shown["Nord/background"] == "#2e3440")
        shown["Nord/2"] = "#a3be8c"
        try await settings.setSetting(descriptor, to: .object(shown), by: .user)
        #expect(settings.fileRoot.value(at: Self.edits) == .object(["Nord/1": "#bf616a", "Nord/2": "#a3be8c"]))
        #expect(settings.snapshot.root.value(at: Self.edits)?["Nord/background"] == "#2e3440")
    }

    /// An entry both files set keeps the person's own value in cmux-next.json when Theme Studio
    /// writes the shown map back.
    @Test func aWriteKeepsThePersonsOwnEntryWhereTheThemeFileSetsTheSameKey() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(##"{ "appearance.theme": "Nord", "colors": { "background": "#2e3440" } }"##, theme: "nord")
        let settings = try Self.controller(home, config: ##"{ "appearance": { "theme": "Nord", "themeFile": "nord", "themeEdits": { "Nord/background": "#000000" } } }"##)
        await settings.reload()
        let descriptor = try #require(SettingsSchema.descriptor(for: Self.edits))
        var shown = try #require(settings.snapshot.root.value(at: Self.edits)?.objectValue)
        #expect(shown["Nord/background"] == "#2e3440")
        shown["Nord/2"] = "#a3be8c"
        try await settings.setSetting(descriptor, to: .object(shown), by: .user)
        #expect(settings.fileRoot.value(at: Self.edits) == .object(["Nord/background": "#000000", "Nord/2": "#a3be8c"]))
    }

    /// A save that does not parse (an editor mid-edit) keeps the last good look and is one notice,
    /// wherever the parse error moves.
    @Test func aBrokenSaveKeepsTheLastGoodLookAndIsOneNotice() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(#"{ "appearance.accent": "blue" }"#, theme: "tokyo")
        let settings = try Self.controller(home, config: #"{ "appearance": { "themeFile": "tokyo" } }"#)
        await settings.reload()
        #expect(settings.snapshot.accent == .blue)
        var notices = SettingsDiagnosticNotices()
        var fingerprints: Set<String> = []
        for broken in [#"{ "appearance.accent": "#, #"{ "appearance.accent": "red", "#] {
            try home.write(broken, theme: "tokyo")
            await settings.reload()
            #expect(settings.snapshot.accent == .blue)
            let problem = try #require(settings.diagnostics.first { $0.kind == .unreadableFile && $0.file == "themes/tokyo.json" })
            #expect(problem.path.isEmpty)
            let update = notices.update(settings.diagnostics, file: settings.fileRoot)
            fingerprints.formUnion(update.announce.filter { $0.file != nil }.map(\.fingerprint))
        }
        #expect(fingerprints.count == 1)
        try home.write(#"{ "appearance.accent": "red" }"#, theme: "tokyo")
        await settings.reload()
        #expect(settings.snapshot.accent == .red)
        #expect(!settings.diagnostics.contains { $0.kind == .unreadableFile })
    }

    /// A theme file that does not parse never stops cmux-next.json's own settings from applying,
    /// even with no last good text (broken from the first load).
    @Test func aBrokenThemeFileNeverHoldsBackCmuxNextJSON() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(#"{ "appearance.accent": "#, theme: "tokyo")
        let design = DesignSettings()
        let settings = try Self.controller(home, config: #"{ "app": { "uiScale": 1.2 }, "appearance": { "themeFile": "tokyo" } }"#, design: design)
        await settings.reload()
        #expect(settings.diagnostics.contains { $0.kind == .unreadableFile && $0.file == "themes/tokyo.json" })
        #expect(abs(design.uiScale - 1.2) < 0.001)
        try Data(#"{ "app": { "uiScale": 1.1 }, "appearance": { "themeFile": "tokyo" } }"#.utf8).write(to: home.config)
        await settings.reload()
        #expect(abs(design.uiScale - 1.1) < 0.001)
        // Its toast opens the Theme File row, not cmux-next.json.
        #expect(SettingsDiagnosticToasts.destination("", file: "themes/tokyo.json") == .row)
    }

    /// An inactive app has no key or main window (pair-e2e launches with CMUX_NEXT_NO_ACTIVATE=1): a
    /// notice that stays until closed goes to the frontmost visible window; a 12-second one waits.
    @Test func aNoticeUntilClosedFindsAWindowWhileTheAppIsInactive() {
        let visible = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                               styleMask: [.titled], backing: .buffered, defer: true)
        defer { visible.closeAfterTest() }
        let hidden = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer { hidden.closeAfterTest() }
        visible.orderFront(nil)
        defer { visible.orderOut(nil) }
        #expect(visible.isVisible && !hidden.isVisible)
        #expect(SettingsDiagnosticToasts.window(style: .untilClosed, key: nil, main: nil, ordered: [hidden, visible]) === visible)
        #expect(SettingsDiagnosticToasts.window(style: .toast, key: nil, main: nil, ordered: [hidden, visible]) == nil)
        #expect(SettingsDiagnosticToasts.window(style: .untilClosed, key: nil, main: nil, ordered: [hidden]) == nil)
        #expect(SettingsDiagnosticToasts.window(style: .toast, key: hidden, main: visible, ordered: []) === hidden)
        #expect(SettingsDiagnosticToasts.window(style: .toast, key: nil, main: visible, ordered: []) === visible)
    }

    /// Settings lists problems; which keys the file sets is no problem.
    @Test func thePageListsNoNoteAsAProblem() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        try home.write(#"{ "appearance.accent": "blue" }"#, theme: "tokyo")
        let settings = try Self.controller(home, config: #"{ "appearance": { "themeFile": "tokyo" } }"#)
        await settings.reload()
        #expect(settings.diagnostics.contains { $0.kind == .setByThemeFile })
        #expect(!settings.pageDiagnostics.contains { $0.kind == .setByThemeFile })
    }

    @Test func aNameThatIsNoThemeFileNameIsReported() async throws {
        let home = try Home()
        defer { withExtendedLifetime(home) {} }
        let settings = try Self.controller(home, config: #"{ "appearance": { "themeFile": "tokyo.json" } }"#)
        await settings.reload()
        #expect(settings.themeFile == nil)
        #expect(settings.diagnostics.contains { $0.path == "appearance.themeFile" && $0.kind == .invalidValue })
    }
}
