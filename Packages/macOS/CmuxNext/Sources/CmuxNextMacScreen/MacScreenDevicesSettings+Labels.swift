import CmuxNextDevices
import Foundation

extension MacScreenDevicesSettings {
    /// Every static text of the card, localized here and cached per in-app language bundle.
    nonisolated struct Labels: Encodable, Equatable, Sendable {
        struct Option: Encodable, Equatable, Sendable {
            var value: String
            var title: String
        }

        struct Columns: Encodable, Equatable, Sendable {
            var time, event, device, host, scope, detail, duration: String
        }

        var thisDeviceSection, thisDeviceBadge, othersSection, noOthers: String
        var fingerprint, rename, renameTitle, nameField, save, cancel, remove: String
        var access: String
        var accessOptions: [Option]
        var sharingSection, sharingToggle, sharingDetail, openSettings, allowed: String
        var agentsToggle, agentsDetail: String
        var relaysSection, relaysEmpty, relaysHelp, addRelay, editRelay, deleteRelay: String
        var deleteRelayTitle, deleteRelayBody, checkRelay, relayOff: String
        var relayName, relayURLs, relayURLsHelp, relayMode: String
        var modeOptions: [Option]
        var relaySecret, relaySecretKeep, relayUsername, relayPassword: String
        var relayEnabled, relayPriority, relayPriorityHelp: String
        var historySection, historyEmpty: String
        var historyColumns: Columns
        var refresh: String
        var copy: String

        @MainActor private static var cached: (bundlePath: String, value: Labels)?

        @MainActor static var current: Labels {
            let bundlePath = Bundle.localizedModule.bundlePath
            if let cached, cached.bundlePath == bundlePath { return cached.value }
            let value = Labels(
                thisDeviceSection: L.t("devices.section.this", "This Mac"),
                thisDeviceBadge: L.t("devices.thisBadge", "This Mac"),
                othersSection: L.t("devices.section.others", "Other Devices"),
                noOthers: L.t("devices.noOthers", "Sign in to cmux on your other Macs to see them here."),
                fingerprint: L.t("devices.fingerprint", "Key fingerprint"),
                rename: L.t("devices.rename", "Rename…"),
                renameTitle: L.t("devices.renameTitle", "Rename Device"),
                nameField: L.t("devices.nameField", "Name"),
                save: L.t("devices.save", "Save"),
                cancel: L.t("devices.cancel", "Cancel"),
                remove: L.t("devices.remove", "Remove…"),
                access: L.t("devices.access", "Mac Screen access to this Mac"),
                accessOptions: MacScreenAccess.all.map { Option(value: $0.value, title: $0.title) },
                sharingSection: L.t("devices.section.sharing", "Mac Screen on This Mac"),
                sharingToggle: L.t("macScreen.home.allowToggle", "Allow Mac Screen on this Mac"),
                sharingDetail: L.t("macScreen.home.shareThisMacOn", "Your devices on this account can connect."),
                openSettings: L.t("macScreen.home.openSettings", "Open System Settings"),
                allowed: L.t("macScreen.home.granted", "Allowed"),
                agentsToggle: CmuxRemoteAgentStrings.settingsToggle,
                agentsDetail: CmuxRemoteAgentStrings.settingsDetail,
                relaysSection: L.t("devices.section.relays", "Relays"),
                relaysEmpty: L.t("devices.relays.empty", "No relays. Sessions connect directly when they can."),
                relaysHelp: L.t("devices.relays.help", "Your own TURN relays for when your Macs can’t reach each other directly. Their secrets are sealed to each of your devices; the device hub never sees them."),
                addRelay: L.t("devices.relays.add", "Add Relay…"),
                editRelay: L.t("devices.relays.edit", "Edit…"),
                deleteRelay: L.t("devices.relays.delete", "Delete"),
                deleteRelayTitle: L.t("devices.relays.deleteTitle", "Delete this relay?"),
                deleteRelayBody: L.t("devices.relays.deleteBody", "Your devices stop using it. Its secret is removed from them."),
                checkRelay: L.t("devices.relays.check", "Check Relay"),
                relayOff: L.t("devices.relays.off", "Off"),
                relayName: L.t("devices.relays.name", "Name"),
                relayURLs: L.t("devices.relays.urls", "TURN URLs"),
                relayURLsHelp: L.t("devices.relays.urlsHelp", "One per line, like turns:turn.example.com:5349."),
                relayMode: L.t("devices.relays.mode", "Authentication"),
                modeOptions: [Option(value: RelayAuthMode.sharedSecret.rawValue, title: modeText(.sharedSecret)),
                              Option(value: RelayAuthMode.static.rawValue, title: modeText(.static))],
                relaySecret: L.t("devices.relays.secret", "Shared secret"),
                relaySecretKeep: L.t("devices.relays.secretKeep", "Leave empty to keep the saved secret."),
                relayUsername: L.t("devices.relays.username", "Username"),
                relayPassword: L.t("devices.relays.password", "Password"),
                relayEnabled: L.t("devices.relays.enabled", "Use this relay"),
                relayPriority: L.t("devices.relays.priority", "Priority"),
                relayPriorityHelp: L.t("devices.relays.priorityHelp", "Lower numbers are tried first."),
                historySection: L.t("devices.section.history", "History"),
                historyEmpty: L.t("devices.history.empty", "No activity yet."),
                historyColumns: Columns(time: L.t("devices.history.time", "Time"), event: L.t("devices.history.event", "Event"),
                                        device: L.t("devices.history.device", "Viewer"), host: L.t("devices.history.host", "Host"),
                                        scope: L.t("devices.history.scope", "Scope"), detail: L.t("devices.history.detail", "Detail"),
                                        duration: L.t("devices.history.duration", "Duration")),
                refresh: L.t("devices.refresh", "Refresh"),
                copy: L.t("devices.copy", "Copy"))
            cached = (bundlePath, value)
            return value
        }
    }
}
