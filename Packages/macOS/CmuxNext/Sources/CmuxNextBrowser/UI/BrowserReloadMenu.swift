import AppKit
import CmuxNextDesign

/// The Reload button's right-click and long-press menu, Chrome 156's (`ReloadButton::CreateMenuModel`): it shows only
/// while the tab's DevTools are open (`BrowserChromeView.reloadMenu()`), with Normal Reload (⌘R), Hard Reload (⇧⌘R)
/// and Empty Cache and Hard Reload, plain rows with no icons as Chrome's. Hard Reload reloads past the caches
/// (``BrowserCacheBypassingReload``, as `browserHardReload` does); Empty Cache and Hard Reload runs DevTools' own
/// action (`WebDevToolsCommand.emptyCacheAndHardReload`) through the tab's host. Each item keeps its target alive
/// (menu item targets are weak). The menu opens as a standard macOS menu in the toolbar's light or dark look
/// (`NSMenu.themeRows(in:)`).
@MainActor
final class BrowserReloadMenu: NSObject {
    private let reloadPage: @MainActor () -> Void
    private let hardReloadPage: @MainActor () -> Void
    private let emptyCacheAndHardReloadPage: @MainActor () -> Void

    private init(reload: @escaping @MainActor () -> Void, hardReload: @escaping @MainActor () -> Void,
                 emptyCacheAndHardReload: @escaping @MainActor () -> Void) {
        reloadPage = reload
        hardReloadPage = hardReload
        emptyCacheAndHardReloadPage = emptyCacheAndHardReload
    }

    static func make(for tab: any BrowserTab, in scope: ThemeScope) -> NSMenu {
        let hardReload: @MainActor () -> Void = {
            if let bypassing = tab as? any BrowserCacheBypassingReload { bypassing.reloadBypassingCache() } else { tab.reload() }
        }
        return make(reload: { tab.reload() }, hardReload: hardReload, emptyCacheAndHardReload: {
            tab.delegate?.browserTab(tab, didRequest: .devTools(.emptyCacheAndHardReload))
        }, in: scope)
    }

    static func make(reload: @escaping @MainActor () -> Void, hardReload: @escaping @MainActor () -> Void,
                     emptyCacheAndHardReload: @escaping @MainActor () -> Void, in scope: ThemeScope) -> NSMenu {
        let target = BrowserReloadMenu(reload: reload, hardReload: hardReload, emptyCacheAndHardReload: emptyCacheAndHardReload)
        let menu = NSMenu()
        let rows: [(String, Selector, String, NSEvent.ModifierFlags)] = [
            (Strings.menuNormalReload, #selector(reloadAction), "r", .command),
            (Strings.menuHardReload, #selector(hardReloadAction), "r", [.command, .shift]),
            (Strings.menuEmptyCacheAndHardReload, #selector(emptyCacheAndHardReloadAction), "", []),
        ]
        for (title, action, key, modifiers) in rows {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            (item.target, item.representedObject) = (target, target)
        }
        return menu.themeRows(in: scope)
    }

    @objc private func reloadAction() { reloadPage() }
    @objc private func hardReloadAction() { hardReloadPage() }
    @objc private func emptyCacheAndHardReloadAction() { emptyCacheAndHardReloadPage() }
}
