public import AppKit
public import CmuxNextCompat
public import CmuxNextControl
import CmuxNextDevices
import Foundation

extension ControlProgramApprovals.Storage {
    /// The list of allowed programs in the app's own Keychain item under `<bundle id>.socket-approvals`: another
    /// program changing it makes macOS ask the person. A build without the data-protection Keychain's entitlement (DEV)
    /// keeps it in the login keychain.
    public static func keychain(bundleID: String, login: LoginKeychain) -> Self {
        let service = bundleID + ".socket-approvals", account = "allowed-programs-v1"
        let modern = DeviceKeychain(service: service, dataProtection: true, loginKeychain: login)
        let file = DeviceKeychain(service: service, loginKeychain: login)
        return Self(load: { (try? modern.read(account)) ?? (try? file.read(account)) },
                    save: { data in if (try? modern.write(data, account: account)) == nil { try? file.write(data, account: account) } })
    }
}

extension SocketConsentPrompt {
    /// Replaces the control service's starting gate with one that asks the person on this card, in `anchor`'s window,
    /// taking Allow only from input `isPersonEvent` says is the person's, and keeps their answers in the Keychain; and
    /// serves `socket.approvals.list` and `socket.approvals.revoke`.
    public static func install(on service: ControlService, login: LoginKeychain, anchor: @escaping @MainActor () -> NSWindow?,
                               isPersonEvent: @escaping @MainActor (NSEvent) -> Bool) {
        let prompt = SocketConsentPrompt()
        prompt.isPersonEvent = isPersonEvent
        prompt.anchor = anchor
        let approvals = ControlProgramApprovals(storage: .keychain(bundleID: Bundle.main.bundleIdentifier ?? "", login: login))
        let server = service.server
        let resolver = ControlCallerResolver.system(ownCode: ControlOwnCode.lazy(bundle: .main),
                                                    untrusted: server.configuration.untrustedProcesses)
        // The gate keeps the card: it lives as long as the router does.
        let gate = ControlConsentGate(caller: { [weak server] in server?.realCaller($0, resolver: resolver) }, approvals: approvals,
                                      holdsNothing: ControlConsentGate.headlessTestLaunch) { question in await prompt.ask(question) }
        service.router.installConsentGate(gate)
        service.router.register(approvals.controlMethods())
    }
}
