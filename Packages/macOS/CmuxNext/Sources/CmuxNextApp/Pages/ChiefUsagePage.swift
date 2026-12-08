import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentIntegrations
import CmuxNextHomeEngine
import CmuxNextPages

nonisolated extension InternalPageID {
    /// Usage & Billing's tab (the id stays `chief-usage`, so a restored tab finds its page).
    static let chiefUsage = InternalPageID(rawValue: "chief-usage")
}

/// Usage & Billing (``PageDescriptor/chiefUsage``) as an internal page tab, one per window: the plan,
/// model usage (with the Chief Usage ledger, chief-usage-analytics-DESIGN.md, as one of its sections)
/// and Cloud's meters. `usage.open` (the sidebar profile menu's Usage row, the palette, `cmux action
/// run`) shows it in every build; `chief.openUsage` (the Chief's row menu in Home) shows the same page
/// and stays unavailable without a local Chief (Release and RC bundle none), where the page leaves the
/// Chief section out. In the home workspace a page tab lands in the column beside the Chief dock
/// (`pageTabPane`), which is Home's right column.
///
/// Leo, 2026-12-07: "the bottom left menu the usage should be directing to the more encompassing model
/// usage/cloud billing maybe."
enum ChiefUsagePageTab {
    static let actionID: ActionID = "chief.openUsage"
    /// The encompassing page's own action: every build has a plan and Cloud to show.
    static let usageActionID: ActionID = "usage.open"
    /// The Chief row menu's item title in Home ("Usage…").
    static var menuTitle: String { ChiefUsagePageProvider.menuTitle }

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        // The bundle and the environment do not change while the app runs: resolved once.
        let tool = ChiefUsageTool.resolve()
        let hasLocalChief = tool != nil || HomeBrainHost.canStart()
        // at launch, so a restored tab finds it; one `optchat-chief usage` run per call, off the
        // main actor, and no tool answers unavailable.
        services.pages.register(WebPageTab(.chiefUsage, symbol: "chart.bar", title: ChiefUsagePageProvider.title) { [weak services] in
            guard let services else { return nil }
            let muxHome = HomeBrainHost.muxHome(tag: services.environment.tag)
            let chief = ChiefUsagePageProvider { arguments in
                guard let tool else { return nil }
                return try await tool.run(arguments, muxHome: muxHome)
            }
            let native = AppPageNativeProvider(services: services, page: .chiefUsage)
            return PageWebView(descriptor: .chiefUsage, routes: [
                PageRoute(prefix: "cmux.chief_usage.", provider: chief),
                PageRoute(prefix: SettingsBillingUsage.summaryOp, provider: billingUsage(services)),
                PageRoute(prefix: "cmux.app.", provider: native),
            ])
        })
        let show: @MainActor (ActionInvocation) -> Void = { [weak services] invocation in
            if let services { _ = services.pages.show(.chiefUsage, in: services.windows.active, focus: invocation.allowsViewChange) }
        }
        registry.bind(actionID, unavailable: {
            hasLocalChief ? nil : ChiefUsagePageProvider.noLocalChief
        }, invoke: show)
        registry.bind(usageActionID, invoke: show)
    }

    /// Settings > Accounts > Billing's read, the same relay of the bundled `cmux --json billing usage`
    /// with the control plane's account usage beside it (PageFactory's Settings parts build it alike).
    private static func billingUsage(_ services: AppServices) -> SettingsBillingUsage {
        SettingsBillingUsage(
            cli: { [bundled = services.bundledCLI] in await bundled.resolve() },
            planName: { BillingStrings.planName($0) },
            accountUsage: { [weak cloud = services.cloud] in
                guard let cloud, cloud.isSignedIn else { return nil }
                return await cloud.includedInference.accountUsage()
            })
    }
}
