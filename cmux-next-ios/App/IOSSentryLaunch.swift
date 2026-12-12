import CmuxMobileSentry
import Foundation

extension IOSSentryConfig {
    /// The configuration this binary was compiled as (project.yml's `SWIFT_ACTIVE_COMPILATION_CONDITIONS`):
    /// AppStore, TestFlight (and TestFlightStaging), Debug (and Demo, which define DEBUG), and Production
    /// or Release (neither defines DEBUG).
    static var current: IOSSentryConfig {
        #if CMUX_MOBILE_APPSTORE
        .appStore
        #elseif CMUX_MOBILE_TESTFLIGHT
        .testFlight
        #elseif DEBUG
        .debug
        #else
        .production
        #endif
    }
}
