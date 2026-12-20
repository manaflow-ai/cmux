public import CmuxNextCompat
import CmuxNextDevices
import Foundation

extension RemoteLayerHelperApprovals.Storage {
    /// The list of added helpers in the app's own Keychain item under `<bundle id>.remote-layer-helpers`: another
    /// program changing it makes macOS ask the person. A build without the data-protection Keychain's entitlement (DEV)
    /// keeps it in the login keychain.
    public static func keychain(bundleID: String, login: LoginKeychain) -> Self {
        let service = bundleID + ".remote-layer-helpers", account = "added-helpers-v1"
        let modern = DeviceKeychain(service: service, dataProtection: true, loginKeychain: login)
        let file = DeviceKeychain(service: service, loginKeychain: login)
        return Self(load: { (try? modern.read(account)) ?? (try? file.read(account)) },
                    save: { data in if (try? modern.write(data, account: account)) == nil { try? file.write(data, account: account) } })
    }
}
