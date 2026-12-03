import Foundation

// A page's location in the Screen Sharing helper (`BrowserPromptKind.helperLocationOff`; CEFPageCapture+Location).
// `helper` is the helper's name as System Settings lists it ("cmux NIGHTLY Helper").
extension Strings {
    /// Why the helper cannot read the location of `origin`, a page cmux allowed it.
    static func helperLocationOff(helper: String, reason: BrowserHelperLocationOff, origin: String) -> String {
        switch reason {
        case .denied:
            String(localized: "browser.location.helperDenied",
                   defaultValue: "\(origin) can’t use your location: Location Services are off for \(helper). Turn on \(helper) in System Settings › Privacy & Security › Location Services.",
                   bundle: .localizedModule)
        case .servicesOff:
            String(localized: "browser.location.helperServicesOff",
                   defaultValue: "\(origin) can’t use your location: Location Services are off on this Mac. Turn on Location Services and \(helper) in System Settings › Privacy & Security › Location Services.",
                   bundle: .localizedModule)
        case .notRunning:
            String(localized: "browser.location.helperNotRunning", defaultValue: "\(origin) can’t use your location: \(helper) didn’t start.",
                   bundle: .localizedModule)
        }
    }
}
