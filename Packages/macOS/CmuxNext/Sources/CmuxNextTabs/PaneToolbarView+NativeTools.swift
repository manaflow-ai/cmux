import AppKit
import CmuxNextDesign
import CmuxNextIcons

extension PaneToolbarView {
    /// Holds the pane's last native chat tool row (disabled, untoggled, no badge) while switching
    /// to another GUI chat whose page has not yet published `pane.tabRowTools.set`, so top-right
    /// buttons do not unload or shift the tab strip between GUI chats.
    func resolveNativeItems(_ items: [PaneTabRowTool], awaiting: Bool) -> [PaneTabRowTool] {
        if !items.isEmpty {
            lastNativeItems = items
            return items
        }
        guard awaiting, !lastNativeItems.isEmpty else { return [] }
        return lastNativeItems.map {
            PaneTabRowTool(
                id: $0.id,
                symbol: $0.symbol,
                label: $0.label,
                enabled: false,
                toggled: false,
                badge: nil,
                menu: [],
                text: $0.text,
                contextMenu: [],
                glass: $0.glass,
                popup: $0.popup
            )
        }
    }

    /// A cmux pack icon name the web side sends where no SF Symbol fits (the Session Info toggle's
    /// two-row `view.list.short`, Leo 2026-11-04: "make our session info button 2 rows too"); nil
    /// leaves an SF Symbol name to TitlebarBandButton, so the other tools keep their symbols.
    static func packGlyph(_ name: String, _ side: CGFloat) -> NSImage? {
        guard NSImage(systemSymbolName: name, accessibilityDescription: nil) == nil else { return nil }
        let icon = IconName(name)
        return IconPack.bundled.drawing(for: icon) == nil ? nil : NSImage.icon(icon, size: side)
    }

    func canReuseNativeButtons(for items: [PaneTabRowTool]) -> Bool {
        guard !items.isEmpty, items.count == nativeButtons.count, items.count == nativeItems.count else { return false }
        let expectedGlassCount = nativeGlass ? items.count : 0
        guard nativeGlassSurfaces.count == expectedGlassCount else { return false }
        for (old, new) in zip(nativeItems, items) {
            if old.id != new.id || old.symbol != new.symbol || old.text != new.text || old.glass != new.glass {
                return false
            }
        }
        return true
    }

    func clearFadingOutNativeViews() {
        guard !fadingOutNativeViews.isEmpty else { return }
        fadingOutNativeViews.forEach { $0.removeFromSuperview() }
        fadingOutNativeViews = []
    }

    func makeNativeButton(for item: PaneTabRowTool, index: Int, addToReveal: Bool) -> (TitlebarBandButton, NativeGlassSurfaceView?) {
        let button = TitlebarBandButton(symbol: item.symbol, text: item.text)
        button.roundsAsTabBarControl = true
        PaneToolbarHeaderGlyph.style(button, fallback: Self.packGlyph)
        configureNativeButton(button, index: index, item: item)
        var glassSurface: NativeGlassSurfaceView?
        if nativeGlass {
            let surface = NativeGlassSurfaceView(frame: .zero)
            addSubview(surface)
            glassSurface = surface
        }
        addSubview(button)
        if addToReveal { reveal.add(button) }
        return (button, glassSurface)
    }

    func configureNativeButton(_ button: TitlebarBandButton, index: Int, item: PaneTabRowTool) {
        button.tag = index
        button.setAccessibilityLabel(item.label)
        button.setAccessibilityIdentifier("cmux.pane.native-toolbar.\(item.id)")
        button.themedToolTip = item.label
        button.state = item.toggled ? .on : .off
        button.isEnabled = item.enabled
        button.badge = item.badge
        button.target = self
        button.action = #selector(pressNative(_:))
        if item.menu.isEmpty {
            button.pressMenu = nil
        } else {
            button.pressMenu = { [weak self, weak button] in self?.pressMenu(item, button) }
#if DEBUG
            let present = button.presentMenu
            button.presentMenu = { [weak self] menu, source in
                self?.nativeMenuPresentationObserver?(menu)
                if let override = self?.nativeMenuPresenterOverride {
                    override(menu, source)
                } else {
                    present(menu, source)
                }
            }
#endif
        }
        button.menuProvider = item.contextMenu.isEmpty ? nil : { [weak self] in self?.contextMenu(for: item) }
        if !item.menu.isEmpty || !item.contextMenu.isEmpty {
            var menuHold: HoverReveal.Hold?
            button.onMenuOpenChange = { [weak self] open in
                guard let self else { return }
                if open {
                    menuHold = self.reveal.hold()
                } else {
                    menuHold?.release()
                    menuHold = nil
                }
            }
        } else {
            button.onMenuOpenChange = nil
        }
    }

    func setNativeButtons(_ items: [PaneTabRowTool]) {
        prunePagePopup(for: items)
        clearFadingOutNativeViews()
        // Fast path when switching between two GUI chats with the same tool slots: update buttons
        // in-place with zero subview churn and zero flicker.
        if canReuseNativeButtons(for: items) {
            nativeItems = items
            for (index, item) in items.enumerated() {
                configureNativeButton(nativeButtons[index], index: index, item: item)
            }
            return
        }
        if PaneToolbarChangesSlot.canAnimateToggle(from: nativeItems, to: items, nativeGlass: nativeGlass,
                                                   glassCount: nativeGlassSurfaces.count) {
            changesSlot.applyToggle(to: items, in: self)
            return
        }
        let wasEmpty = nativeButtons.isEmpty
        let outgoingButtons = nativeButtons
        let outgoingGlass = nativeGlassSurfaces
        outgoingButtons.forEach { reveal.remove($0) }
        if items.isEmpty && !wasEmpty && window != nil && Motion.tabs.duration(.crossfade) > 0 {
            let outgoing: [NSView] = outgoingGlass + outgoingButtons + changesSlot.takeCollapsingViews()
            changesSlot.snap(present: false)
            for view in outgoing {
                if let button = view as? NSControl { button.isEnabled = false }
                view.wantsLayer = true
            }
            fadingOutNativeViews = outgoing
            Motion.tabs.animate(.crossfade, in: self, {
                for view in outgoing { view.animator().alphaValue = 0 }
            }, completion: { [weak self] in
                for view in outgoing { view.removeFromSuperview() }
                self?.fadingOutNativeViews.removeAll { v in outgoing.contains { $0 === v } }
            })
        } else {
            changesSlot.snap(present: items.contains(where: { $0.id == PaneToolbarChangesSlot.toolID }))
            outgoingButtons.forEach { $0.removeFromSuperview() }
            outgoingGlass.forEach { $0.removeFromSuperview() }
        }
        nativeGlassSurfaces = []
        // A chat's own menu ("chat-menu") is a tool like the others, last in the row.
        nativeItems = items
        nativeButtons = items.enumerated().map { index, item in
            let (button, surface) = makeNativeButton(for: item, index: index, addToReveal: true)
            if let surface { nativeGlassSurfaces.append(surface) }
            return button
        }
        if wasEmpty && !nativeButtons.isEmpty && window != nil {
            for view in (nativeGlassSurfaces as [NSView]) + (nativeButtons as [NSView]) {
                view.wantsLayer = true
                if let layer = view.layer {
                    Motion.tabs.set(layer, "opacity", to: Float(view.alphaValue), fade: .crossfade, from: Float(0))
                }
            }
        }
    }

}
