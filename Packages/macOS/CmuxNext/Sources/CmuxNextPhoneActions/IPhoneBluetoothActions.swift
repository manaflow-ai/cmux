public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextPhone
public import CmuxNextWakeups

/// iPhone Use's Bluetooth status and its one button (plans/cmux-next/iphone-use.md): the phone service reads the
/// status on the app's work lanes, and `phone.allowBluetooth` (Settings > iPhone Use, the phone tab, the palette,
/// `cmux phone allow-bluetooth`) asks for the one Bluetooth permission through the Mac's Bluetooth helper, then reads
/// the status again. No window and no wizard.
@MainActor
public struct IPhoneBluetoothActions {
    public init() {}
    public static func wire(into registry: ActionRegistry, phones: PhoneService, requestBluetooth: @escaping @MainActor () -> Void,
                            work: BackgroundWork) {
        phones.statusReader = IPhoneBluetoothStatusReader(work: work, macName: { await MacName().computerName() })
        // Cable's checks run devicectl on the Xcode the phone backend uses (its DEVELOPER_DIR), like the Bluetooth driver, and
        // ask the Cable helper whether this Mac's CoreDevice loads.
        phones.cableReader = IPhoneCableReader(runner: PhoneProcessRunner(developerDirectory: phones.live?.developerDirectory), work: work,
                                               helper: phones.cableHelper)
        phones.allowBluetooth = { [weak registry] in
            _ = registry?.perform("phone.allowBluetooth", invocation: ActionInvocation(origin: .user))
        }
        phones.openIPhoneUseSettings = { [weak registry] in
            _ = registry?.perform("openSettings", invocation: ActionInvocation(arguments: ["setting": .string("iphoneUse.mode")], origin: .user))
        }
        IPhoneCameraActions.wire(into: registry, phones: phones)
        registry.bindEffect("phone.allowBluetooth", effect: { [weak phones] _ in
            requestBluetooth()
            phones?.readAllowedBluetooth()
            return .done
        })
    }
}
