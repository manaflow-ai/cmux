import AppKit
import CmuxNextActions
import CmuxNextSidebarActions
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The footer's plus shares the avatar row and respects the existing visibility preference.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarCreateButtonTests {
    struct Harness {
        let model: SidebarModel
        let design: DesignSettings
        let sidebar: SidebarView
        let window: NSWindow

        func settle() {
            sidebar.renderNow()
            sidebar.needsLayout = true
            sidebar.layoutSubtreeIfNeeded()
        }

        func frame(of view: NSView) -> NSRect { sidebar.convert(view.bounds, from: view) }
    }

    private func make(style: SidebarPlusStyle = .compact) async -> Harness {
        _ = NSApplication.shared
        let model = SidebarModel()
        model.profileAvatar = SidebarAvatar(name: "Default", color: .blue)
        let design = DesignSettings()
        design.sidebarSections.plus = style
        let sidebar = SidebarView(model: model, design: design)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        let harness = Harness(model: model, design: design, sidebar: sidebar, window: window)
        for _ in 0..<20 {
            harness.settle()
            if sidebar.footerBand.profileControl != nil { break }
            await Task.yield()
        }
        harness.settle()
        return harness
    }

    @Test(arguments: DensityPreset.allCases)
    func theFooterShowsACreateButtonAfterTheAvatar(_ density: DensityPreset) async throws {
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        design.densityTokens = density.tokens
        let h = await make()
        defer { h.window.close() }
        let button = h.sidebar.createButton
        #expect(button.superview != nil && !button.isHidden && button.alphaValue > 0.5, "the Create button shows")
        #expect(button.accessibilityIdentifier() == "cmux.sidebar.create")
        #expect(button.accessibilityLabel() == CmuxNextSidebar.Strings.createButton)

        let frame = h.frame(of: button)
        // In the footer row, at the sidebar's bottom.
        #expect(frame.maxY <= h.sidebar.bounds.maxY && frame.minY >= h.sidebar.bounds.maxY - 3 * frame.height, "frame \(frame)")
        // The footer uses the same trailing accessory column as rows and group headers. Keep the
        // full hit target clear of the sidebar's resize band as well.
        let avatar = try #require(h.sidebar.footerBand.profileControl?.view)
        let avatarFrame = h.frame(of: avatar)
        // A full hit target, as tall as the avatar's row (a723: the footer row's height), not glyph-sized.
        #expect(frame.width >= avatarFrame.height - 0.5 && frame.height >= avatarFrame.height - 0.5,
                "hit target \(frame.size), avatar \(avatarFrame.size)")
        #expect(frame.minX > h.sidebar.bounds.midX, "search \(frame) on the right half")
        let column = SidebarStyle.trailingColumnCenterX(sidebarWidth: h.sidebar.bounds.width)
        #expect(abs(frame.midX - column) <= 0.51,
                "search \(frame) centers on the shared trailing column \(column)")
        let band = SidebarResizeBand(width: max(Metrics.dividerHitWidth, SidebarResizeBand.minimumWidth),
                                     gutter: Metrics.mainPaneGutter)
        #expect(frame.maxX <= h.sidebar.bounds.maxX - band.inside + 0.51,
                "search \(frame) reaches into the resize band \(band)")
        #expect(abs(frame.midY - avatarFrame.midY) <= 1, "search \(frame) on the avatar's line \(avatarFrame)")
        // The spaces dots never cover it.
        if !h.sidebar.profileBar.isHidden {
            #expect(!h.frame(of: h.sidebar.profileBar).intersects(frame) || h.sidebar.profileBar.leadingInset != nil,
                    "dots \(h.frame(of: h.sidebar.profileBar)) over Create \(frame)")
        }
    }

    @Test func keyboardAndVoiceOverRequestTheMenuOncePerPress() async {
        let h = await make()
        defer { h.window.close() }
        var requests = 0
        h.sidebar.createMenuProvider = { requests += 1; return nil }
        let button = h.sidebar.createButton
        #expect(button.takesKeyFocus)
        button.performClick(nil)
        #expect(requests == 1)
        #expect(button.accessibilityPerformPress())
        #expect(requests == 2)
    }

    @Test func menuUsesLiveBindingsAndOnlyTheFiveCreationCommands() throws {
        let registry = ActionRegistry(catalog: ActionCatalog.all, aliases: ActionCatalog.legacyAliases)
        let before = registry.sidebarCreateMenu()
        let full = registry.sidebarCreateMenu(icons: true)
        #expect(full.items.map(\.title) == before.items.map(\.title))
        #expect(full.items.map(\.keyEquivalent) == before.items.map(\.keyEquivalent))
        #expect(before.items.allSatisfy { $0.image == nil })
        #expect(full.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil })
        if #available(macOS 14.4, *) {
            #expect(full.items.last?.subtitle == "SSH")
            #expect(before.items.last?.subtitle != "SSH")
        }
        let rows = before.items.map { ActionRegistry.menuRun(of: $0)?.id.rawValue }
        #expect(rows == ["newTab", "newWindow", "space.new", nil, "newWorkspaceGroup", "remote.newGroup"])
        try #require(before.items.count == 6)
        #expect(before.items[3].isSeparatorItem)
        #expect(before.items[4].title == SidebarGroup.named(""))
        #expect(before.items[5].title == registry.title(for: "remote.newGroup"))
        #expect(before.items[0].keyEquivalent == registry.effectiveShortcut(for: "newTab")?.key)
        registry.setShortcutOverride(Shortcut("j", modifiers: [.control]), for: "newTab")
        let menu = registry.sidebarCreateMenu()
        #expect(menu.items.first?.keyEquivalent == "j")
        #expect(menu.items.first?.keyEquivalentModifierMask == .control)
        #expect(registry.effectiveShortcut(for: "commandPalette") != nil)
        #expect(registry.effectiveShortcut(for: "globalSearch") != nil)
    }

    @Test func firstSpaceIsOfferedOnlyInTheCreationMenuWhenTheSwitcherIsHidden() throws {
        let registry = ActionRegistry(catalog: ActionCatalog.all, aliases: ActionCatalog.legacyAliases)
        var runs = 0
        registry.bind("space.new", handler: { runs += 1 })
        SpacesMenuVisibility(switcherShown: { false }, spaceCount: { 1 }).install(in: registry)
        let normal = try #require(registry.makeMenuItem(for: "space.new"))
        let validator = try #require(normal.target as? any NSMenuItemValidation)
        #expect(!validator.validateMenuItem(normal))
        #expect(normal.isHidden)
        let menu = registry.sidebarCreateMenu()
        let create = try #require(menu.item(at: 2))
        #expect(validator.validateMenuItem(create))
        #expect(!create.isHidden)
        menu.performActionForItem(at: 2)
        #expect(runs == 1)
    }

    @Test func offRestoresSearchWithoutRequestingAMenu() async {
        let h = await make(style: .off)
        defer { h.window.close() }
        var searches = 0, menus = 0
        h.sidebar.onSearch = { searches += 1 }
        h.sidebar.createMenuProvider = { menus += 1; return nil }
        for choice: SidebarPlusStyle in [.off, .compact, .full, .off] {
            h.design.sidebarSections.plus = choice
            h.settle()
            let button = h.sidebar.createButton
            #expect(button.accessibilityIdentifier() == (choice == .off ? "cmux.sidebar.search" : "cmux.sidebar.create"))
            button.performClick(nil)
        }
        #expect(searches == 2)
        #expect(menus == 2)
    }

    @Test func theSettingHidesTheButton() async {
        let h = await make()
        defer { h.window.close() }
        var preferences = h.design.sidebarSections
        preferences.showSearchButton = false
        h.design.sidebarSections = preferences
        for _ in 0..<20 {
            h.settle()
            if h.sidebar.createButton.isHidden { break }
            await Task.yield()
        }
        #expect(h.sidebar.createButton.isHidden)
    }
}
