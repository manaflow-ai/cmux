import AppKit
import CmuxNextBookmarks
import CmuxNextBrowser
import CmuxNextSettings
import Foundation

/// The address bar's App hooks (Chrome parity, u2573): its right-click menu's "Always Show Full URLs", "Search Bar
/// Layout" and "Manage Search Engines…", on every bar of an engine from its start, and site icons in its suggestion rows.
extension AppServices {
    func installOmnibarMenu(on engine: OmniboxSuggestionEngine) {
        engine.display.setShowsFullURLs = { [weak self] full in
            guard let settings = self?.settings else { return }
            // task-owner: one settings write; ends when it lands (the snapshot brings it back to every bar).
            Task { @MainActor in
                do { try await settings.setSetting(at: BrowserOmnibarSetting.showFullURLsPath, to: .bool(full), by: .user) } catch { NSSound.beep() }
            }
        }
        engine.display.appMenuItems = { [weak self] in [AddressBarLayoutMenuRow.item(settings: self?.settings)].compactMap(\.self) }
        engine.display.manageSearchEngines = { [weak self] in try? self?.settingsWindow.show(section: .browser, setting: BrowserOmnibarSetting.searchEnginePath.joined(separator: ".")) }
    }

    func installOmnibarHooks(on entry: BrowserEntry) {
        // The icon an open tab of the site shows, else the site's /favicon.ico, fetched as this tab
        // fetches icons (its profile; a Chromium tab through its own request context).
        entry.state.rowFavicon = { [weak self, weak tab = entry.tab] url in
            guard let self, let tab, let origin = BookmarkURL.faviconKey(for: url),
                  let address = URL(string: siteFaviconAddress(origin: origin)) else { return nil }
            return await tab.fetchFavicon(address)
        }
    }
}
