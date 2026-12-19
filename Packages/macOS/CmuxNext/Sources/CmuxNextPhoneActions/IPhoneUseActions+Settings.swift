public import AppKit
public import CmuxNextPhone
public import CmuxNextSettings

extension IPhoneUseActions {
    /// ``wire(_:mode:window:activityChanged:)`` from the person's `iphoneUse.*` settings as they are now: the mode the
    /// rules read and the connection (`iphoneUse.connection`) the phone service decides with. `settings` nil (no
    /// settings yet) reads as the defaults.
    public static func wire(_ phones: PhoneService, settings: @escaping @MainActor () -> IPhoneUseSettings?,
                            window: @escaping @MainActor () -> NSWindow? = { nil },
                            activityChanged: @escaping @MainActor () -> Void) {
        phones.connectionPreference = { connectionPreference(settings()) }
        wire(phones, mode: { CmuxNextPhone.IPhoneUseMode(rawValue: settings()?.mode.rawValue ?? "") ?? .default },
             window: window, activityChanged: activityChanged)
    }

    /// The setting's connection as the phone service reads it (the raw values are the same).
    nonisolated static func connectionPreference(_ settings: IPhoneUseSettings?) -> IPhoneConnectionPreference {
        IPhoneConnectionPreference(rawValue: settings?.connection.rawValue ?? "") ?? .default
    }
}
