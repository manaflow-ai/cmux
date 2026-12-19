import Foundation
import Observation

/// Opens Linux on this iPhone (the `onboarding.ondeviceLinux` experiment) from wherever it is offered:
/// Connect your Mac in setup and the empty Workspaces list. The shell's root presents it.
@MainActor
@Observable
public final class OnDeviceLinuxLauncher {
    public static let shared = OnDeviceLinuxLauncher()

    /// The machine's id: its workspace and tabs name it as their Mac.
    public nonisolated static let deviceID = "ondevice-linux"

    public var isPresented = false

    /// Whether this build can offer it: DEV builds (Debug, Demo), the ones with developer switches and the
    /// guest. Views read the switch itself with `@AppStorage(DevSwitch.ondeviceLinux.key)`, so it applies live.
    public static var isCompiledIn: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Whether `switchValue` (the switch's stored value) offers it in this build.
    public static func offers(_ switchValue: String) -> Bool { isCompiledIn && switchValue == "on" }

    public func open() { isPresented = true }
}
