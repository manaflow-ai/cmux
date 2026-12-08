import Foundation

/// The More (⋮) menu's own row and submenu titles, matching Helium's structure where a row reads
/// cleaner in the menu than its action's palette title. Titles live in Localizable.xcstrings and
/// ProfileActions.xcstrings.
nonisolated struct BrowserMoreMenuStrings {
    static var history: String { ProfileMenuSpec.text("menu.profile.history", "History") }
    static var downloads: String { ProfileMenuSpec.text("menu.profile.downloads", "Downloads") }
    static var bookmarks: String { ProfileMenuSpec.text("menu.profile.bookmarks", "Bookmarks") }
    static var tabGroups: String {
        String(localized: "menu.browserMore.tabGroups", defaultValue: "Tab Groups", bundle: .localizedModule)
    }
    static var extensions: String { ProfileMenuSpec.text("menu.profile.extensions", "Extensions") }
    static var deleteBrowsingData: String {
        String(localized: "menu.browserMore.deleteBrowsingData", defaultValue: "Delete Browsing Data…", bundle: .localizedModule)
    }
    static var findInPage: String {
        String(localized: "menu.browserMore.findInPage", defaultValue: "Find in Page", bundle: .localizedModule)
    }
    static var findAndEdit: String {
        String(localized: "menu.browserMore.findAndEdit", defaultValue: "Find and Edit", bundle: .localizedModule)
    }
    static var saveAndShare: String {
        String(localized: "menu.browserMore.saveAndShare", defaultValue: "Save and Share", bundle: .localizedModule)
    }
    static var takeScreenshot: String {
        String(localized: "menu.browserMore.takeScreenshot", defaultValue: "Take Screenshot", bundle: .localizedModule)
    }
    static var screenshotFullPage: String {
        String(localized: "menu.browserMore.screenshotFullPage", defaultValue: "Screenshot Full Page", bundle: .localizedModule)
    }
    static var moreTools: String {
        String(localized: "menu.browserMore.moreTools", defaultValue: "More Tools", bundle: .localizedModule)
    }
    static var developerTools: String {
        String(localized: "menu.browserMore.developerTools", defaultValue: "Developer Tools", bundle: .localizedModule)
    }
    static var javaScriptConsole: String {
        String(localized: "menu.browserMore.javaScriptConsole", defaultValue: "JavaScript Console", bundle: .localizedModule)
    }
    static var focusMode: String {
        String(localized: "menu.browserMore.focusMode", defaultValue: "Focus Mode", bundle: .localizedModule)
    }
    static var customizeCmux: String {
        String(localized: "menu.browserMore.customizeCmux", defaultValue: "Customize cmux", bundle: .localizedModule)
    }
    static var settings: String {
        String(localized: "menu.browserMore.settings", defaultValue: "Settings", bundle: .localizedModule)
    }
    static var cut: String {
        String(localized: "menu.browserMore.cut", defaultValue: "Cut", bundle: .localizedModule)
    }
    static var copy: String {
        String(localized: "menu.browserMore.copy", defaultValue: "Copy", bundle: .localizedModule)
    }
    static var paste: String {
        String(localized: "menu.browserMore.paste", defaultValue: "Paste", bundle: .localizedModule)
    }
}
