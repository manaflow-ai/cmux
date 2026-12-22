import CmuxNextBrowser
import CmuxNextMobile
import CmuxNextMobileHost

/// The iPhone host as the browser's passkey phone: a page's request goes to the approved iPhones that
/// listen, and the answer hostd checked comes back for Chromium to check again.
final class PhonePasskeyBridge: CEFPhonePasskeys {
    private let host: IPhoneHostService

    init(host: IPhoneHostService) { self.host = host }

    var isListening: Bool { host.passkeyPhoneListens }

    func credential(for request: CEFPhonePasskeyRequest) async -> String? {
        let ask = MobileHostPasskeyAsk(kind: request.creates ? .create : .get, origin: request.origin,
                                       rpID: request.rpID, crossOrigin: request.crossOrigin, optionsJSON: request.optionsJSON)
        guard case .answer(let json) = await host.answerPasskey(ask) else { return nil }
        return json
    }
}
