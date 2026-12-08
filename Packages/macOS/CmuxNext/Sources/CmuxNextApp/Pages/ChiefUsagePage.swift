import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentIntegrations
import CmuxNextHomeEngine
import CmuxNextPages

nonisolated extension InternalPageID {
    static let chiefUsage = InternalPageID(rawValue: "chief-usage")
}

/// Usage & Billing (``PageDescriptor/chiefUsage``) as an internal page tab, one per window. `usage.open` (the
/// profile menu's Usage row, the palette) shows it in every build; `chief.openUsage` (the Chief's row menu in
/// Home) shows it too and is unavailable without a local Chief, where the page leaves the Chief section out.
enum ChiefUsagePageTab {
    static let actionID: ActionID = "chief.openUsage"
    static var menuTitle: String { ChiefUsagePageProvider.menuTitle }

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        let tool = ChiefUsageTool.resolve(), hasLocalChief = tool != nil || HomeBrainHost.canStart()
        services.pages.register(WebPageTab(.chiefUsage, symbol: "chart.bar", title: ChiefUsagePageProvider.title) { [weak services] in
            guard let services else { return nil }
            let muxHome = HomeBrainHost.muxHome(tag: services.environment.tag)
            let chief = ChiefUsagePageProvider { arguments in try await tool?.run(arguments, muxHome: muxHome) }
            // Settings > Accounts > Billing's read (PageFactory's Settings parts build the same one).
            let billing = SettingsBillingUsage(cli: { [bundled = services.bundledCLI] in await bundled.resolve() }, planName: { BillingStrings.planName($0) },
                                               accountUsage: { [weak cloud = services.cloud] in cloud?.isSignedIn == true ? await cloud?.includedInference.accountUsage() : nil })
            return PageWebView(descriptor: .chiefUsage, routes: [PageRoute(prefix: "cmux.chief_usage.", provider: chief),
                                                                 PageRoute(prefix: SettingsBillingUsage.summaryOp, provider: billing),
                                                                 PageRoute(prefix: "cmux.app.", provider: AppPageNativeProvider(services: services, page: .chiefUsage))])
        })
        let show: @MainActor (ActionInvocation) -> ActionEffect = { [weak services] invocation in
            if let services { _ = services.pages.show(.chiefUsage, in: services.windows.active, focus: invocation.allowsViewChange) }
            return .done
        }
        registry.bindEffect(actionID, unavailable: { hasLocalChief ? nil : ChiefUsagePageProvider.noLocalChief }, effect: show)
        registry.bindEffect("usage.open", effect: show)
    }
}
