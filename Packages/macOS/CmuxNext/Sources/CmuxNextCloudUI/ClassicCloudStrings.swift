import Foundation

/// The words of the Cloud v1 pane, its dialogs and its failures (the paid Classic account's machines).
nonisolated enum ClassicCloudStrings {
    static var title: String { String(localized: "cloud.classic.title", defaultValue: "Cloud v1", table: "Cloud", bundle: .localizedModule) }
    static var refresh: String { String(localized: "cloud.classic.refresh", defaultValue: "Refresh", table: "Cloud", bundle: .localizedModule) }
    static var newMachine: String { String(localized: "cloud.classic.newMachine", defaultValue: "New Machine", table: "Cloud", bundle: .localizedModule) }
    static var newWorkspace: String { String(localized: "cloud.classic.newWorkspace", defaultValue: "New Workspace", table: "Cloud", bundle: .localizedModule) }
    static var pause: String { String(localized: "cloud.classic.pause", defaultValue: "Pause", table: "Cloud", bundle: .localizedModule) }
    static var resume: String { String(localized: "cloud.classic.resume", defaultValue: "Resume", table: "Cloud", bundle: .localizedModule) }
    static var rename: String { String(localized: "cloud.classic.rename", defaultValue: "Rename", table: "Cloud", bundle: .localizedModule) }
    static var delete: String { String(localized: "cloud.classic.delete", defaultValue: "Delete", table: "Cloud", bundle: .localizedModule) }
    static var more: String { String(localized: "cloud.classic.more", defaultValue: "More", table: "Cloud", bundle: .localizedModule) }
    static var name: String { String(localized: "cloud.classic.name", defaultValue: "Name", table: "Cloud", bundle: .localizedModule) }
    static var optional: String { String(localized: "cloud.classic.optional", defaultValue: "Optional", table: "Cloud", bundle: .localizedModule) }
    static var memory: String { String(localized: "cloud.classic.memory", defaultValue: "Size", table: "Cloud", bundle: .localizedModule) }
    static var defaultSize: String { String(localized: "cloud.classic.defaultSize", defaultValue: "Default", table: "Cloud", bundle: .localizedModule) }
    static var empty: String { String(localized: "cloud.classic.empty", defaultValue: "No machines yet", table: "Cloud", bundle: .localizedModule) }
    static var needsPlan: String { String(localized: "cloud.classic.needsPlan", defaultValue: "Cloud v1 needs a paid cmux Classic plan.", table: "Cloud", bundle: .localizedModule) }
    static var gone: String { String(localized: "cloud.classic.gone", defaultValue: "This machine is no longer available.", table: "Cloud", bundle: .localizedModule) }
    static var deleteBody: String { String(localized: "cloud.classic.deleteMachineBody", defaultValue: "This permanently deletes the machine and everything stored on it. This cannot be undone.", table: "Cloud", bundle: .localizedModule) }
    static var unreachableDetail: String { String(localized: "cloud.classic.state.unreachable", defaultValue: "Couldn't connect", table: "Cloud", bundle: .localizedModule) }
    static func deleteTitle(_ name: String) -> String { String(format: String(localized: "cloud.classic.deleteMachineTitle", defaultValue: "Delete machine “%@”?", table: "Cloud", bundle: .localizedModule), name) }

    static func state(_ state: ClassicCloudMachineSession.State) -> String {
        switch state {
        case .connected: String(localized: "cloud.classic.state.connected", defaultValue: "Connected", table: "Cloud", bundle: .localizedModule)
        case .connecting: String(localized: "cloud.classic.state.connecting", defaultValue: "Connecting…", table: "Cloud", bundle: .localizedModule)
        case .ready: String(localized: "cloud.classic.state.ready", defaultValue: "Running", table: "Cloud", bundle: .localizedModule)
        case .paused: String(localized: "cloud.classic.state.paused", defaultValue: "Paused", table: "Cloud", bundle: .localizedModule)
        case .starting: String(localized: "cloud.classic.state.starting", defaultValue: "Starting…", table: "Cloud", bundle: .localizedModule)
        case .failed: String(localized: "cloud.classic.state.failed", defaultValue: "Failed", table: "Cloud", bundle: .localizedModule)
        case .unreachable: String(localized: "cloud.classic.state.unreachable", defaultValue: "Couldn't connect", table: "Cloud", bundle: .localizedModule)
        }
    }
}
