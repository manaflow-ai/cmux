import AppKit
import CmuxNextAccount
import CmuxNextActions
import CmuxNextPages

nonisolated extension InternalPageID {
    static let artifacts = InternalPageID(rawValue: "artifacts")
}

/// The Artifacts page (``ArtifactsPageProvider``) as an internal page tab, one per window: the signed-in
/// person's artifacts on cmux-platform (`/v1/artifacts`), read through `cmux cloud artifacts-relay`. It needs
/// the account only, no agent daemon and no Cloud machine; signed out, every read answers sign in. It came
/// back from the Stats page file, which left with the agent daemon (Stats read its socket).
@MainActor
enum ArtifactsPageTab {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        // At launch, so a restored tab finds it.
        services.pages.register(WebPageTab(.artifacts, symbol: "shippingbox", title: ArtifactsPageProvider.title) { [weak services] in
            let authChanges = services.map { s in ArtifactsPageProvider.authChanges { s.account.auth.isSignedIn ? s.account.auth.user?.id : nil } }
            return ArtifactsPageProvider.page(fetch: { @MainActor [weak services] read in
                guard let services else { throw CloudCallRefusal(code: "transport", message: "") }
                let a = try await CloudCLICall(cli: services.bundledCLI).artifactsRead(path: read.path, query: read.query,
                                                                                   signedIn: services.account.auth)
                return ArtifactsReply(status: a.status, body: a.body, contentType: a.contentType, commit: a.commit, size: a.size)
            }, authChanges: authChanges)
        })
        registry.bindEffect("artifacts.show") { [weak services] invocation in
            if let services { _ = services.pages.show(.artifacts, in: services.windows.active, focus: invocation.allowsViewChange) }
            return .done
        }
    }
}
