import Foundation

/// Strings of cmux's own passkey request dialog (`CEFWebAuthnPrompts`).
extension Strings {
    static func webAuthnSignInTitle(_ site: String) -> String {
        String(localized: "browser.webauthn.signInTitle", defaultValue: "Sign in to \(site) with a passkey?", bundle: .localizedModule)
    }
    static func webAuthnCreateTitle(_ site: String) -> String {
        String(localized: "browser.webauthn.createTitle", defaultValue: "Create a passkey for \(site)?", bundle: .localizedModule)
    }
    static func webAuthnFrame(_ topOrigin: String) -> String {
        String(localized: "browser.webauthn.frame", defaultValue: "A frame inside \(topOrigin) asks.", bundle: .localizedModule)
    }
    static func webAuthnTab(_ name: String) -> String {
        String(localized: "browser.webauthn.tab", defaultValue: "Tab: \(name)", bundle: .localizedModule)
    }
    static var webAuthnNoGesture: String {
        String(localized: "browser.webauthn.noGesture", defaultValue: "The page asked by itself, with no click or key press.", bundle: .localizedModule)
    }
    static var webAuthnNotOnScreen: String {
        String(localized: "browser.webauthn.notOnScreen", defaultValue: "The page is not on screen.", bundle: .localizedModule)
    }
    static var webAuthnSignInNext: String {
        String(localized: "browser.webauthn.signInNext",
               defaultValue: "Continue to choose a passkey with Touch ID, your phone or a security key.", bundle: .localizedModule)
    }
    static var webAuthnCreateNext: String {
        String(localized: "browser.webauthn.createNext",
               defaultValue: "Continue to save a new passkey with Touch ID, your phone or a security key.", bundle: .localizedModule)
    }
    static var webAuthnCancel: String {
        String(localized: "browser.webauthn.cancel", defaultValue: "Cancel", bundle: .localizedModule)
    }
    static var webAuthnContinue: String {
        String(localized: "browser.webauthn.continue", defaultValue: "Continue", bundle: .localizedModule)
    }
    static var webAuthnUsePhone: String {
        String(localized: "browser.webauthn.usePhone", defaultValue: "Use iPhone", bundle: .localizedModule)
    }
    static var webAuthnPhoneNext: String {
        String(localized: "browser.webauthn.phoneNext", defaultValue: "Use iPhone to approve in cmux on your iPhone.", bundle: .localizedModule)
    }
    static var webAuthnPhoneWaitingTitle: String {
        String(localized: "browser.webauthn.phoneWaitingTitle", defaultValue: "Approve on your iPhone", bundle: .localizedModule)
    }
    static func webAuthnPhoneWaiting(_ site: String) -> String {
        String(localized: "browser.webauthn.phoneWaiting", defaultValue: "cmux on your iPhone shows the request for \(site).", bundle: .localizedModule)
    }
}
