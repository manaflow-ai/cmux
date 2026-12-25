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
        // A row's site icon (Leo 2026-12-12: "we need to probably be having more favicons in our browser search results"),
        // one read for every row kind (`TabFaviconStore.settledFace`): the one known for its site (the favicon cache, the
        // origin's kept icon, its disk read awaited), else, when `fetching`, the store's own fetch as this tab fetches
        // icons (its failure memory included), awaited. Never fetched for the typed address.
        entry.state.rowFavicon = { [weak self, weak entry] url, fetching, onUpdate in
            guard let self, let entry, let origin = BookmarkURL.faviconKey(for: url) else { return nil }
            let image = await favicons.settledFace(for: siteFaviconAddress(origin: origin), profile: browserProfiles.engineProfile(forTab: entry.key),
                                                   tab: TabFaviconLiveTab(readFavicon: { [weak tab = entry.tab] in tab?.favicon }, keepsOrigin: { [weak tab = entry.tab] in switch tab?.state.phase { case .committed, .finished, nil: true; case .idle, .provisional, .failed: false } }, fetch: { [weak tab = entry.tab] url in guard let tab else { return nil }; return .some(await tab.fetchFavicon(url)) }), origin: origin, persist: !cache.browserTabs.isIncognitoTab(entry.key),
                                                   fetching: fetching, onFresh: { onUpdate(NSImage(cgImage: $0.cgImage, size: .zero)) })
            return image.map { NSImage(cgImage: $0.cgImage, size: .zero) }
        }
    }
}
