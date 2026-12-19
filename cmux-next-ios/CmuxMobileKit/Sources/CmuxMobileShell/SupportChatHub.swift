#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileAuth
import CmuxMobileLive
import CmuxMobileModel
import Foundation
import SwiftUI

/// The support chat's client on the app's authenticated mobile API client (``LiveAPI``: the same base
/// URL, build space and Stack token as every other mobile API call).
struct LiveSupportChatClient: SupportChatClient {
    let api: LiveAPI

    func thread(after: String?) async throws -> SupportThreadPage {
        do {
            return try JSONDecoder().decode(SupportThreadPage.self, from: try await api.supportThread(after: after))
        } catch {
            throw Self.mapped(error)
        }
    }

    func send(_ message: SupportOutgoing) async throws -> SupportMessage {
        do {
            return try JSONDecoder().decode(SupportMessage.self, from: try await api.postSupportMessage(message.requestBody))
        } catch {
            throw Self.mapped(error)
        }
    }

    func attachment(id: String) async throws -> Data {
        do {
            return try await api.supportAttachment(id: id)
        } catch {
            throw Self.mapped(error)
        }
    }

    /// The support routes answer `{"error":"<code>","message":"..."}`: the message, else the text as it came.
    static func serviceMessage(_ raw: String) -> String {
        struct Body: Decodable { var message: String? }
        return (try? JSONDecoder().decode(Body.self, from: Data(raw.utf8)))?.message ?? raw
    }

    /// `support_disabled` as the chat names it; a service failure as its message; transport errors as they are.
    static func mapped(_ error: any Error) -> any Error {
        if LiveAPI.isSupportDisabled(error) { return SupportChatFailure.disabled }
        if let failure = error as? LiveAPI.Failure { return SupportChatFailure.refused(serviceMessage(failure.message)) }
        return error
    }
}

/// The signed-in account's support chat: one store per account for the app's life, so a reply push
/// and the open screen read the same thread and outbox.
@MainActor
enum SupportChatHub {
    private static var current: (userID: String, store: SupportChatStore)?

    /// The account's store; nil when signed out or in mock mode. Settings shows it only while the
    /// `support.chat` switch is on (it reads the switch itself, so a flip applies live).
    static func store(auth: CmuxMobileAuthModel) -> SupportChatStore? {
        guard auth.isSignedIn, let base = auth.apiBaseURL, let user = auth.user else { return nil }
        if let current, current.userID == user.id { return current.store }
        let api = LiveAPI(baseURL: base, buildSpace: auth.buildSpace) { [auth] in try await auth.serviceAccessToken(forceRefresh: $0) }
        let store = SupportChatStore(client: LiveSupportChatClient(api: api), storage: SupportOutbox.file(userID: user.id))
        current = (user.id, store)
        return store
    }

    /// Settings > Contact Support's page; nil while there is no store.
    static func page(auth: CmuxMobileAuthModel) -> (() -> AnyView)? {
        #if DEBUG
        // DEBUG mock mode (no service): the screen on its "replied" fixture, so the row and the push route can be tried.
        if auth.apiBaseURL == nil { return { AnyView(SupportChatScreen(store: SupportChatFixture.replied.store())) } }
        #endif
        guard let store = store(auth: auth) else { return nil }
        return { AnyView(SupportChatScreen(store: store)) }
    }

    /// A `support_reply` push: `userInfo["kind"]`, or `kind` under `cmuxSupport` (the service's), `cmux` or `cmuxMobile`.
    nonisolated static func isSupportReply(_ userInfo: [AnyHashable: Any]) -> Bool {
        let kind = "support_reply"
        if userInfo["kind"] as? String == kind { return true }
        for key in ["cmuxSupport", "cmux", "cmuxMobile"] {
            if let nested = userInfo[key] as? [String: Any], nested["kind"] as? String == kind { return true }
        }
        return false
    }

    /// A reply arrived: the open chat polls now.
    static func replyArrived() {
        NotificationCenter.default.post(name: SupportChatStore.replyNotification, object: nil)
    }
}
#endif
