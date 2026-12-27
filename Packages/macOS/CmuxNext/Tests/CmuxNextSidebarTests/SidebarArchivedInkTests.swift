import AppKit
import CmuxNextTestSupport
import CmuxTheme
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// An archived workspace row reads as dimmed in every window, see-through ones too (Aziz, 2026-12-02: no dimming in
/// NIGHTLY with a background picture at `appearance.backgroundOpacity` 0.55, dark). A see-through window's quieter
/// inks hold over the worst desktop behind it (`ThemeTokens.inks`), and in a dark theme that pulls the tertiary step
/// all the way back to the title's ink: the archived name drew exactly like a live one. `SidebarArchivedAtGroupEndTests`
/// only checked the archived flag, never the ink, and only in the default opaque theme.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarArchivedInkTests {
    static let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xFFFFFF))
    static let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x1D1D1F))

    static func seeThrough(_ input: ThemeInput, _ opacity: Double) -> ThemeInput {
        var input = input
        input.backgroundOpacity = opacity
        return input
    }

    /// The WCAG contrast between `a` and `b`, each painted over `ground`.
    static func contrast(_ a: NSColor, _ b: NSColor, over ground: ThemeRGB) -> Double {
        func rgb(_ c: NSColor) -> ThemeRGB {
            let c = c.usingColorSpace(.sRGB)!
            return ThemeRGB(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent),
                            alpha: Double(c.alphaComponent)).composited(over: ground)
        }
        return rgb(a).contrast(with: rgb(b))
    }

    /// The archived name against the live title, as drawn over the window's background.
    static func archivedVsLive(_ input: ThemeInput) -> Double {
        let tokens = ThemeTokens.derive(from: input)
        let title = tokens.sidebarTitle.nsColor
        let archived = SidebarStyle.archivedNameInk(own: title, tertiary: tokens.textTertiary.nsColor)
        return contrast(archived, title, over: tokens.windowBackground.withAlpha(1))
    }

    /// The cause, pinned: a dark see-through window's tertiary step is the title's own ink.
    @Test func aDarkSeeThroughWindowsTertiaryStepIsTheTitlesInk() {
        let tokens = ThemeTokens.derive(from: Self.seeThrough(Self.dark, 0.55))
        #expect(tokens.textTertiary.contrast(with: tokens.sidebarTitle) < SidebarStyle.archivedInkMinimumContrast)
    }

    /// Every window, opaque or see-through, light or dark, draws an archived name apart from a live one.
    @Test(arguments: [1.0, 0.85, 0.55, 0.3])
    func anArchivedNameReadsDimmedAtEveryOpacity(opacity: Double) {
        for input in [Self.dark, Self.light] {
            let apart = Self.archivedVsLive(Self.seeThrough(input, opacity))
            #expect(apart >= SidebarStyle.archivedInkMinimumContrast, "opacity \(opacity), dark \(input.foreground == Self.dark.foreground): \(apart)")
        }
    }

    /// An opaque theme keeps the shipped look: the tertiary step itself (archiving-DESIGN.md), no opacity of its own.
    @Test func anOpaqueWindowKeepsTheTertiaryStep() {
        for input in [Self.dark, Self.light] {
            let tokens = ThemeTokens.derive(from: input)
            let ink = SidebarStyle.archivedNameInk(own: tokens.sidebarTitle.nsColor, tertiary: tokens.textTertiary.nsColor)
            #expect(ink.alphaComponent == tokens.textTertiary.nsColor.alphaComponent)
            #expect(Self.contrast(ink, tokens.textTertiary.nsColor, over: tokens.windowBackground.withAlpha(1)) < 1.001)
        }
    }

    /// The real row views in a dark see-through window: the archived row's title draws apart from the live rows'.
    @Test func archivedRowViewsDrawDimmedInADarkSeeThroughWindow() throws {
        _ = NSApplication.shared
        var archived = SidebarWorkspace(id: WorkspaceID("old"), title: "old")
        archived.isArchived = true
        let live = SidebarWorkspace(id: WorkspaceID("new"), title: "new")
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [.workspace(live), .workspace(archived)])],
                                 activeWorkspaceID: nil)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 400)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 260, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(sidebar)
        let input = Self.seeThrough(Self.dark, 0.55)
        let scope = ThemeScope(level: .room)
        defer { withExtendedLifetime(scope) {} }
        scope.setOverride(try #require(ThemeSpec("Archived Ink Dark")), input: input, animated: false)
        scope.root(sidebar)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)

        func title(_ id: String) throws -> NSColor {
            let row = try #require(sidebar.list.rowViews[.workspace(WorkspaceID(id))] as? WorkspaceRowView)
            row.updateLayer()
            return row.title.textColor
        }
        let ground = ThemeTokens.derive(from: input).windowBackground.withAlpha(1)
        let apart = Self.contrast(try title("old"), try title("new"), over: ground)
        #expect(apart >= SidebarStyle.archivedInkMinimumContrast, "archived vs live title: \(apart)")
    }
}
