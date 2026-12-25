import AppKit
import CmuxNextActions
import CmuxNextAgentActivity; import CmuxNextWakeups
import CmuxNextCompat
import CmuxNextCloud
import CmuxNextPages

nonisolated extension InternalPageID {
    static let stats = InternalPageID(rawValue: "stats")
    static let artifacts = InternalPageID(rawValue: "artifacts")
    static let review = InternalPageID(rawValue: "review")
}

/// The Stats page (``StatsPageProvider``, hq#1920) and the Artifacts page as internal page tabs, one per
/// window. Stats is a preview feature until styled: `stats.show` needs `labs.previewFeatures`.
enum StatsPageTab {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        // at launch, so a restored tab finds it; one request line per call to this app's acpmux,
        // and no acpmux answers unavailable.
        services.pages.register(WebPageTab(.stats, symbol: "chart.bar.xaxis", title: StatsPageProvider.title) { [weak services] in
            let socket = services.flatMap(QuitAgents.environment)?.socketPath
            let provider = StatsPageProvider(allowed: { [weak services] in
                services?.settings?.snapshot.previewFeatures == true
            }) { line in
                guard let socket else { return nil }
                return try await AgentActivityLineConnection.oneShot(path: socket, send: line, deadline: .seconds(30))
            }
            return PageWebView(descriptor: .stats, routes: [PageRoute(prefix: "cmux.stats.", provider: provider)])
        })
        registry.bind("stats.show", unavailable: { [weak services] in
            services?.settings?.snapshot.previewFeatures == true ? nil : StatsPageProvider.previewRefusal
        }, invoke: { [weak services] _ in
            if let services { _ = services.pages.show(.stats, in: services.windows.active, focus: true) }
        })
        // The Artifacts page (``ArtifactsPageProvider``): on for everyone; signed out, every read answers sign in.
        services.pages.register(WebPageTab(.artifacts, symbol: "shippingbox", title: ArtifactsPageProvider.title) { [weak services] in
            let authChanges = services.map { s in ArtifactsPageProvider.authChanges { s.cloud.auth.isSignedIn ? s.cloud.auth.user?.id : nil } }
            return ArtifactsPageProvider.page(fetch: { @MainActor [weak services] read in // the daemon's cloud.artifacts.read
                guard let services, let socket = await services.machines.local.connection?.endpoint?.socketPath else { throw CloudCallRefusal(code: "transport", message: "") }
                let a = try await CloudCLICall(cli: services.bundledCLI).artifactsRead(path: read.path, query: read.query, signedIn: services.cloud.auth, socket: socket)
                return ArtifactsReply(status: a.status, body: a.body, contentType: a.contentType, commit: a.commit, size: a.size)
            }, authChanges: authChanges)
        })
        registry.bindEffect("artifacts.show") { [weak services] invocation in
            if let services { _ = services.pages.show(.artifacts, in: services.windows.active, focus: invocation.allowsViewChange) }
            return .done
        }
        // The Review inbox (``ReviewPageProvider``; Leo, 2026-12-14: "man ok cmux ought to have a better way to
        // surface and examine all these..."): each op is one request line to this app's acpmux, which reads
        // GitHub and runs every action; no acpmux answers unavailable.
        services.pages.register(WebPageTab(.review, symbol: "tray.full", title: ReviewPageProvider.title) { [weak services] in
            let socket = services.flatMap(QuitAgents.environment)?.socketPath
            let provider = ReviewPageProvider { line, deadline in
                guard let socket else { return nil }
                return try await AgentActivityLineConnection.oneShot(path: socket, send: line, deadline: deadline)
            }
            return PageWebView(descriptor: .review, routes: [PageRoute(prefix: "cmux.review.", provider: provider)])
        })
        registry.bindEffect("review.show") { [weak services] invocation in
            if let services { _ = services.pages.show(.review, in: services.windows.active, focus: invocation.allowsViewChange) }
            return .done
        }
    }
}
