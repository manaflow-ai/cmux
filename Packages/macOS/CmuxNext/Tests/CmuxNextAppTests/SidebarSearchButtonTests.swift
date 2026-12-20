import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The sidebar's Search button (plans/cmux-next/sidebar-search.md; Lawrence 2026-10-20: "in sidebar
/// bottom left we should add a search icon button for search"): a magnifying glass at the footer row's
/// right end (Lawrence 2026-10-27), the profile avatar at its left, a full hit target, labeled for VoiceOver, that hands its own view
/// to the App as the palette's anchor. `sidebar.showSearchButton` off hides it.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarSearchButtonTests {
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

    private func make() async -> Harness {
        _ = NSApplication.shared
        let model = SidebarModel()
        model.profileAvatar = SidebarAvatar(name: "Default", color: .blue)
        let design = DesignSettings()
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
    func theFooterShowsASearchButtonAfterTheAvatar(_ density: DensityPreset) async throws {
        let design = DesignSettings.shared
        let saved = design.densityTokens
        defer { design.densityTokens = saved }
        design.densityTokens = density.tokens
        let h = await make()
        defer { h.window.close() }
        let button = h.sidebar.searchButton
        #expect(button.superview != nil && !button.isHidden && button.alphaValue > 0.5, "the search button shows")
        #expect(button.accessibilityIdentifier() == "cmux.sidebar.search")
        #expect(button.accessibilityLabel() == Strings.searchButton)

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
                    "dots \(h.frame(of: h.sidebar.profileBar)) over search \(frame)")
        }
    }

    @Test func pressingTheButtonOpensSearchAnchoredToIt() async {
        let h = await make()
        defer { h.window.close() }
        var anchors: [NSView] = []
        h.sidebar.onSearch = { anchors.append($0) }
        h.sidebar.searchButton.performClick(nil)
        #expect(anchors.count == 1)
        #expect(anchors.first === h.sidebar.searchButton)
    }

    @Test func theSettingHidesTheButton() async {
        let h = await make()
        defer { h.window.close() }
        var preferences = h.design.sidebarSections
        preferences.showSearchButton = false
        h.design.sidebarSections = preferences
        for _ in 0..<20 {
            h.settle()
            if h.sidebar.searchButton.isHidden { break }
            await Task.yield()
        }
        #expect(h.sidebar.searchButton.isHidden)
    }

    @Test func bottomControlsRespectDisabledSearch() async {
        TunableStore.shared.register(SidebarTunables.all)
        let saved = TunableStore.shared.override(SidebarTunables.bottomControls.key)
        TunableStore.shared.set(SidebarTunables.bottomControls.key, .choice(SidebarBottomControlsVariant.searchField.rawValue))
        defer { TunableStore.shared.set(SidebarTunables.bottomControls.key, saved) }

        let h = await make()
        defer { h.window.close() }
        var preferences = h.design.sidebarSections
        preferences.showSearchButton = false
        h.design.sidebarSections = preferences
        for _ in 0..<20 {
            h.settle()
            if h.sidebar.activeBottomControls == nil { break }
            await Task.yield()
        }
        #expect(h.sidebar.activeBottomControls == nil)
        #expect(h.sidebar.bottomControls.searchField.isHidden)
    }

    @Test func bottomControlsVeilTheLegacyProfileFromVoiceOver() async {
        TunableStore.shared.register(SidebarTunables.all)
        let saved = TunableStore.shared.override(SidebarTunables.bottomControls.key)
        TunableStore.shared.set(SidebarTunables.bottomControls.key, .choice(SidebarBottomControlsVariant.largeTargets.rawValue))
        defer { TunableStore.shared.set(SidebarTunables.bottomControls.key, saved) }

        let h = await make()
        defer { h.window.close() }
        let legacy = h.sidebar.footerBand.profileControl?.view
        h.settle()
        #expect(legacy != nil)
        #expect(legacy?.isAccessibilityElement() == false)
        #expect(!h.sidebar.bottomControls.avatarButton.isHidden)

        TunableStore.shared.set(SidebarTunables.bottomControls.key, .choice(SidebarBottomControlsVariant.standard.rawValue))
        for _ in 0..<20 {
            h.settle()
            if legacy?.isAccessibilityElement() == true { break }
            await Task.yield()
        }
        #expect(legacy?.isAccessibilityElement() == true)
    }
}
