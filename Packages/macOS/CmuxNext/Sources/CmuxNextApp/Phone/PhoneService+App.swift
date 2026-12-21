import CmuxNextControl
import CmuxNextPhone
import Foundation

extension PhoneService {
    /// The app's phone service for `launch`: iOS simulators, Android emulators and real phones.
    static func app(launch: LaunchIdentity) -> PhoneService {
        let folder = SidebarSnapshotFile.buildDirectory(launch: launch).appending(path: "phone", directoryHint: .isDirectory)
        // One SimulatorKit host serves the iOS backend's input and the phone tabs' live screens; one registry the real-phone drivers.
        let simulatorKit = SimulatorKitHID(developerDirectory: SimulatorKitHID.selectedDeveloperDirectory()), drivers = IPhoneDriverRegistry()
        let backend = PlatformPhoneBackend(ios: XcodePhoneBackend(simulatorKit: simulatorKit, drivers: drivers),
                                           android: AndroidSDK.locate().map { AndroidPhoneBackend(sdk: $0) })
        return PhoneService(backend: backend, recordings: folder.appending(path: "recordings", directoryHint: .isDirectory),
                            scratch: FileManager.default.temporaryDirectory.appending(path: "cmux-phone", directoryHint: .isDirectory),
                            live: simulatorKit, drivers: drivers)
    }
}
