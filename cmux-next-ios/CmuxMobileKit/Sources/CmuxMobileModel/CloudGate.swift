import Foundation

/// Whether the iPhone app has cmux Cloud: Cloud Chiefs, Cloud chats and machines, Automations,
/// Connect GitHub, Cloud teammates and addresses in New Message, Cloud notifications and cloud
/// group links.
///
/// Off in every build, Release and DEV alike, with no developer switch (Aziz, 2026-12-03: "also
/// remove everything cloud related on iOS. we will reimplement it at a much later time."). The code
/// stays so it can come back; its entry points and launch wiring read this one value:
///
/// - `ChiefCloudConfig.current` answers nil and `ChiefSources.start` takes no Cloud config, so the
///   phone starts no Cloud Chief, makes no Cloud call (`ChiefSources.account` is nil) and Settings
///   lists no Cloud rows.
/// - Home has no Cloud chats button and no Cloud sheet; a Cloud push opens nothing.
/// - New Message addresses the Mac's Chiefs and agent chats only (people are messaged through the Cloud).
/// - A cloud group link (`cmux.com/g/…`) opens nothing; the Chief info page has no Computer card;
///   a Mac-away Chief offers no Ask Cloud Chief.
///
/// The Mac's own Chief and Home over the Mac link are not Cloud and stay.
public enum CloudGate {
    /// The one value: false until Cloud is rebuilt for the iPhone. A task-local so the dormant Cloud
    /// code's own tests can still run it (`CloudGate.$enabled.withValue(true) { … }`); nothing in the
    /// app sets it.
    @TaskLocal public static var enabled = launchDefault

    /// False, except in a DEBUG run of the in-action states report that asks for the dormant Cloud
    /// screens (`CMUX_MOBILE_FAULTS=cloud.gate=on`): it flips only this value.
    static var launchDefault: Bool {
        #if DEBUG
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        return raw.split(separator: ",").contains("cloud.gate=on")
        #else
        return false
        #endif
    }
}
