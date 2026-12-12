import Foundation

// A page's link to another app, asked in the prompt bar (BrowserExternalApps).
extension Strings {
    /// The prompt's title, the app first ("Open Slack?"); the asking site goes in the line under it (``externalAppPrompt``).
    static func externalAppTitle(app: String) -> String {
        String(localized: "browser.externalApp.title", defaultValue: "Open \(app)?", bundle: .localizedModule)
    }
    /// The line under the title: `origin` is the asking site's host ("acme-team.slack.com"), never its URL.
    static func externalAppPrompt(origin: String, app: String) -> String {
        guard !origin.isEmpty else {
            return String(localized: "browser.externalApp.prompt.thisPage", defaultValue: "This page wants to open “\(app)”.", bundle: .localizedModule)
        }
        return String(localized: "browser.externalApp.prompt", defaultValue: "\(origin) wants to open “\(app)”.", bundle: .localizedModule)
    }
    static var externalAppAlwaysAllow: String {
        String(localized: "browser.externalApp.alwaysAllow", defaultValue: "Always allow on this site", bundle: .localizedModule)
    }
    /// A page's return to an app no app on this Mac opens (`BrowserPromptKind.noAppForScheme`).
    static func externalAppNone(origin: String, scheme: String) -> String {
        guard !origin.isEmpty else {
            return String(localized: "browser.externalApp.none.thisPage",
                          defaultValue: "No app on this Mac opens this page’s “\(scheme):” link.", bundle: .localizedModule)
        }
        return String(localized: "browser.externalApp.none",
                      defaultValue: "No app on this Mac opens \(origin)’s “\(scheme):” link.", bundle: .localizedModule)
    }
    static var externalAppOpen: String { String(localized: "browser.externalApp.open", defaultValue: "Open", bundle: .localizedModule) }
}
