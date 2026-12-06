#if os(iOS)
import CmuxMobileModel
import Foundation

/// Launch options read from the process (DEBUG verification hooks included).
public struct ShellLaunchOptions: Sendable {
    public var initialTab: String?
    public var sidebarOpen = false
    public var demo: String?
    public var forceSetup = false
    public var initialEmail: String?
    /// DEBUG: open setup on the Connect your Mac step, with no Mac until a
    /// few seconds in (the presence flip, for recordings).
    public var setupPairDemo = false
    /// DEBUG: open setup on this page (`SetupFlow.Step` case name), the pages
    /// before it under it (`-cmux-mobile-setup-step notifications`).
    public var setupStep: String?
    /// DEBUG: setup's active space has no Mac online (`-cmux-mobile-setup-no-mac`).
    public var setupNoMac = false
    /// DEBUG: setup's account has never connected a Mac (`-cmux-mobile-setup-never-paired`;
    /// implies `-cmux-mobile-setup-no-mac`).
    public var setupNeverPaired = false
    /// DEBUG: where mock setup's online Macs stand on this iPhone
    /// (`-cmux-mobile-setup-approval STATE[,STATE…]`, one per online Mac: connecting, asking,
    /// refused, allowed; default allowed). `demo`: connecting until Connect your Mac shows, then
    /// the Mac asks and allows the phone a few seconds later (recordings).
    public var setupApproval: String?
    /// DEBUG: Welcome shows a failed sign-in's message (`-cmux-mobile-welcome-error`).
    public var welcomeError = false
    /// DEBUG: open Settings on this page (`SettingsRoute` case name).
    public var settingsPage: String?
    /// A launch with no demo or forced page goes back to the workspace and
    /// tab that were open (design/terminal P10). `-cmux-mobile-no-restore` opts out.
    public var restoresLastLocation = true

    public init(arguments given: [String] = ProcessInfo.processInfo.arguments) {
        let arguments = UIStates.expand(given) // `-CmuxState NAME` is its flags (CMUX-2258)
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        #if DEBUG
        initialTab = value("-cmux-mobile-tab")
        sidebarOpen = arguments.contains("-cmux-mobile-sidebar-open")
        demo = value("-cmux-mobile-demo") ?? DeveloperOptions.launchDemo.flatMap { DemoDriver.names.contains($0) ? $0 : nil }
        forceSetup = arguments.contains("-cmux-mobile-setup")
        initialEmail = value("-cmux-mobile-email")
        setupPairDemo = arguments.contains("-cmux-mobile-setup-pair")
        if setupPairDemo { forceSetup = true }
        setupStep = value("-cmux-mobile-setup-step")
        setupNeverPaired = arguments.contains("-cmux-mobile-setup-never-paired")
        setupNoMac = setupNeverPaired || arguments.contains("-cmux-mobile-setup-no-mac")
        setupApproval = value("-cmux-mobile-setup-approval")
        if setupStep != nil || setupNoMac { forceSetup = true }
        welcomeError = arguments.contains("-cmux-mobile-welcome-error")
        settingsPage = value("-cmux-mobile-settings-page")
        restoresLastLocation = initialTab == nil && settingsPage == nil && demo == nil && !sidebarOpen
            && !arguments.contains("-CmuxMobileDemo") && DeveloperOptions.launchDemo == nil
        #endif
        if arguments.contains("-cmux-mobile-no-restore") { restoresLastLocation = false }
    }
}
#endif
