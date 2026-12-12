import AppKit
import CmuxNextBookmarks
import CmuxNextBrowser
import CmuxNextFavicons
import CmuxNextSettings
import Foundation

/// The address bar's App hooks (Chrome parity, u2573): its right-click
/// menu's "Always Show Full URLs" and "Manage Search Engines…", and site
/// icons in its suggestion rows.
extension AppServices {
    func installOmnibarHooks(on entry: BrowserEntry) {
        guard let display = entry.state.suggestionEngine?.display else { return }
        display.setShowsFullURLs = { [weak self] full in
            guard let settings = self?.settings else { return }
            // task-owner: one settings write; ends when it lands (the snapshot brings it back to every bar).
            Task { @MainActor in
                do { try await settings.setSetting(at: BrowserOmnibarSetting.showFullURLsPath, to: .bool(full), by: .user) } catch {
                    NSSound.beep()
                }
            }
        }
        display.manageSearchEngines = { [weak self] in
            try? self?.settingsWindow.show(section: .browser, setting: BrowserOmnibarSetting.searchEnginePath.joined(separator: "."))
        }
        // A row's site icon: the one known for its site, else fetched as this tab fetches icons (`TabFaviconStore.rowIcon`).
        entry.state.rowFavicon = { [weak self, weak entry] url, fetching in
            guard let self, let entry, let origin = BookmarkURL.faviconKey(for: url) else { return nil }
            return await favicons.rowIcon(at: siteFaviconAddress(origin: origin), origin: origin, profile: browserProfiles.engineProfile(forTab: entry.key),
                                          persist: !cache.browserTabs.isIncognitoTab(entry.key), fetching: fetching) { await entry.tab.fetchFavicon($0) }
        }
    }
}
