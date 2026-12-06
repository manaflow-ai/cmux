import Foundation

/// Security interstitial, Safe Browsing, HTTPS-First, ClickFix, and download
/// danger strings for the browser module (Resources/Localizable.xcstrings).
extension Strings {
    // Safe Browsing interstitials (CMUX-2524)
    static func safeBrowsingTitle(for threat: SafeBrowsingThreat) -> String {
        switch threat {
        case .socialEngineering:
            String(localized: "browser.safeBrowsing.title.phishing", defaultValue: "Deceptive site ahead", bundle: .localizedModule)
        case .malware, .potentiallyHarmfulApplication:
            String(localized: "browser.safeBrowsing.title.malware", defaultValue: "Dangerous site", bundle: .localizedModule)
        case .unwantedSoftware:
            String(localized: "browser.safeBrowsing.title.unwanted", defaultValue: "Site ahead contains harmful programs", bundle: .localizedModule)
        }
    }

    static func safeBrowsingMessage(for threat: SafeBrowsingThreat, host: String) -> String {
        switch threat {
        case .socialEngineering:
            String(localized: "browser.safeBrowsing.message.phishing",
                   defaultValue: "Attackers on \(host) may trick you into doing something dangerous like installing software or revealing personal information.",
                   bundle: .localizedModule)
        case .malware, .potentiallyHarmfulApplication:
            String(localized: "browser.safeBrowsing.message.malware",
                   defaultValue: "Attackers currently on \(host) might attempt to install dangerous programs on your computer.",
                   bundle: .localizedModule)
        case .unwantedSoftware:
            String(localized: "browser.safeBrowsing.message.unwanted",
                   defaultValue: "Attackers on \(host) might attempt to trick you into installing programs that harm your browsing experience.",
                   bundle: .localizedModule)
        }
    }

    static func safeBrowsingDetails(host: String) -> String {
        String(localized: "browser.safeBrowsing.details",
               defaultValue: "Safe Browsing identified \(host) as unsafe. Proceeding puts your security and privacy at risk.",
               bundle: .localizedModule)
    }

    static var safeBrowsingProceed: String {
        String(localized: "browser.safeBrowsing.proceed", defaultValue: "Visit this unsafe site", bundle: .localizedModule)
    }

    // HTTPS-First interstitial (CMUX-2526)
    static var httpsFirstTitle: String {
        String(localized: "browser.httpsFirst.title", defaultValue: "Connection is not secure", bundle: .localizedModule)
    }

    static func httpsFirstMessage(host: String) -> String {
        String(localized: "browser.httpsFirst.message",
               defaultValue: "\(host) doesn’t support a secure connection with HTTPS.",
               bundle: .localizedModule)
    }

    static func httpsFirstDetails(host: String) -> String {
        String(localized: "browser.httpsFirst.details",
               defaultValue: "Attackers can see and change information you send or receive from \(host) over an unencrypted HTTP connection.",
               bundle: .localizedModule)
    }

    static var httpsFirstProceed: String {
        String(localized: "browser.httpsFirst.proceed", defaultValue: "Continue to HTTP site", bundle: .localizedModule)
    }

    // ClickFix clipboard warning (CMUX-2524)
    static func clickFixWarning(origin: String, preview: String) -> String {
        String(localized: "browser.clickFix.warning",
               defaultValue: "\(origin) copied a shell command to your clipboard. Sites sometimes disguise malware commands as verification steps.\n\(preview)",
               bundle: .localizedModule)
    }

    static var clickFixClearClipboard: String {
        String(localized: "browser.clickFix.clearClipboard", defaultValue: "Clear Clipboard", bundle: .localizedModule)
    }

    static var clickFixKeepAnyway: String {
        String(localized: "browser.clickFix.keepAnyway", defaultValue: "Keep Anyway", bundle: .localizedModule)
    }
}
