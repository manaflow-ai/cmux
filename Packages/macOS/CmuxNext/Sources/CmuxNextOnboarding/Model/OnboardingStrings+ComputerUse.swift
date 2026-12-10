import Foundation

/// The Computer Use setup window's text.
extension OnboardingStrings {
    /// The window's title in the Window menu and for VoiceOver.
    static var computerUseTitle: String { String(localized: "onboarding.computerUse.title", defaultValue: "Computer Use", bundle: .localizedModule) }
    static var computerUseHeading: String {
        String(localized: "onboarding.computerUse.heading", defaultValue: "Turn On Computer Use", bundle: .localizedModule)
    }
    static var computerUseBody: String {
        String(localized: "onboarding.computerUse.body", defaultValue: "Agents can use your apps when you ask them to.", bundle: .localizedModule)
    }
    /// The body once every grant is on.
    static var computerUseReady: String {
        String(localized: "onboarding.computerUse.ready", defaultValue: "Computer Use is ready.", bundle: .localizedModule)
    }
    static var computerUseAllow: String { String(localized: "onboarding.computerUse.allow", defaultValue: "Allow", bundle: .localizedModule) }
    /// Allow's VoiceOver label, naming the grant ("Allow Accessibility").
    static func computerUseAllowNamed(_ name: String) -> String {
        String(format: String(localized: "onboarding.computerUse.allow.named", defaultValue: "Allow %@", bundle: .localizedModule), name)
    }
    static var computerUseDone: String { String(localized: "onboarding.computerUse.done", defaultValue: "Done", bundle: .localizedModule) }
    static var computerUseNotNow: String { String(localized: "onboarding.computerUse.notNow", defaultValue: "Not Now", bundle: .localizedModule) }
    static func computerUseName(_ pane: ComputerUsePermissionPane) -> String {
        switch pane {
        case .accessibility: String(localized: "onboarding.computerUse.accessibility", defaultValue: "Accessibility", bundle: .localizedModule)
        case .screenRecording: String(localized: "onboarding.computerUse.screenshots", defaultValue: "Screenshots", bundle: .localizedModule)
        }
    }
    static func computerUseLine(_ pane: ComputerUsePermissionPane) -> String {
        switch pane {
        case .accessibility:
            String(localized: "onboarding.computerUse.accessibility.line",
                   defaultValue: "Lets agents click and type in your apps", bundle: .localizedModule)
        case .screenRecording:
            String(localized: "onboarding.computerUse.screenshots.line",
                   defaultValue: "Lets agents see the window they work in", bundle: .localizedModule)
        }
    }
    /// The drag panel's line: the helper's name, then the grant's (both shown bold).
    static func computerUseDragLine(helper: String, grant: String) -> String {
        String(format: String(localized: "onboarding.computerUse.panel.drag",
                              defaultValue: "Drag %1$@ to the list above to allow %2$@", bundle: .localizedModule), helper, grant)
    }
    /// The drag panel's second line: a dropped helper lands switched off in the list.
    static var computerUseTurnOn: String {
        String(localized: "onboarding.computerUse.panel.turnOn", defaultValue: "Then turn it on.", bundle: .localizedModule)
    }
    /// The running app's channel as its Dock names it (`bundle` is its bundle id): cmux, cmux NIGHTLY,
    /// cmux RC or cmux STAGING. The install and update notes name it, so a release user is never told
    /// to install cmux NIGHTLY. A dev build has no signed helper of its own: it names NIGHTLY, the
    /// signed build that follows the same branch.
    nonisolated static func channelAppName(_ bundle: String?) -> String {
        guard let bundle else { return "cmux" }
        let channel = { (name: String) in bundle == name || bundle.hasPrefix(name + ".") }
        if channel("com.cmuxterm.app.rc") { return "cmux RC" }
        if channel("com.cmuxterm.app.staging") { return "cmux STAGING" }
        if channel("com.cmuxterm.app.nightly") || channel("com.cmuxterm.app.debug") {
            return "cmux NIGHTLY"
        }
        return "cmux"
    }
    /// No Developer ID signed helper: the fix is a signed build of `app` (``channelAppName(_:)``).
    static func computerUseHelperUnavailable(app: String) -> String {
        String(format: String(localized: "onboarding.computerUse.helper.unavailable",
                              defaultValue: "Computer Use is unavailable in this build. Install %@ to use it.", bundle: .localizedModule), app)
    }
    /// Computer Use is off, so its grants are unknown until Allow turns it on.
    static var computerUseOff: String {
        String(localized: "onboarding.computerUse.off",
               defaultValue: "Computer Use is off. Allow turns it on, then shows its permissions here.", bundle: .localizedModule)
    }
    /// The helper does not speak this build's protocol.
    static func computerUseHelperVersionMismatch(app: String) -> String {
        String(format: String(localized: "onboarding.computerUse.helper.versionMismatch",
                              defaultValue: "The Computer Use helper doesn't match this version of cmux. Update %@ to fix it.", bundle: .localizedModule), app)
    }
    static var computerUseHelperFailed: String {
        // retry-prompt-ok: restarting the helper ends its running session; the person chooses it
        String(localized: "onboarding.computerUse.helper.failed",
               defaultValue: "The cmux Computer Use helper did not respond. Restart the helper to try again.", bundle: .localizedModule)
    }
    static var computerUseRestart: String {
        String(localized: "onboarding.computerUse.restart", defaultValue: "Restart", bundle: .localizedModule)
    }
}
