import CmuxNextActions
import CmuxNextApps
import CmuxNextDaemon
import CmuxNextPages
import CmuxNextPalette
import CmuxNextSettings

/// App Store actions (app-platform.md 3): automation never installs; installs and removals pass the consent card.
enum AppStoreHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        // The App Store is an internal page (a tab of the active window).
        services.pages.register(services.apps)
        CustomizeTryOnPage.bindRevert(into: registry, cli: { [bundled = services.bundledCLI] in await bundled.resolve() }, window: { [weak services] in services?.windows.active?.window })
        // Hidden until it is ready (`showsAppStore`, Labs): off in the palette, menus, keys, CLI and MCP.
        registry.addSettingOffReason(["appStore.show", "appStore.showInstalled"]) { [weak services] in services?.settings?.snapshot.showsAppStore == true ? nil : CmuxConfigSnapshot.appStoreHiddenReason }
        // `category` (cmux's features) is still accepted and ignored: those are Settings now.
        registry.bind("appStore.show", invoke: { invocation in
            let app = invocation["app"]?.stringValue?.trimmingCharacters(in: .whitespaces)
            services.apps.showStore(appID: app?.isEmpty == false ? app : nil, tab: invocation["tab"]?.stringValue.flatMap(AppStoreTab.init(argument:)), focus: invocation.allowsViewChange)
        })
        registry.bind("appStore.showInstalled", invoke: { invocation in services.apps.showStore(tab: .installed, focus: invocation.allowsViewChange) })
        // Hide and unhide (V9): apps-set hidden with the invocation's origin (the supervisor decides); the app keeps running.
        func bindHidden(_ id: ActionID, _ hidden: Bool) {
            registry.bind(id, run: { invocation in
                let appID = invocation["app"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? ""
                let apps = services.apps
                if let reason = apps.client.unavailableReason { throw Self.unavailable(reason) }
                guard apps.client.app(appID)?.installed == true else {
                    throw ActionFailure(message: RefusalStrings.text("refusal.app.unknown", "No installed app with that id."))
                }
                let origin = AppOrigin(rawValue: invocation.origin.rawValue) ?? .script
                registry.track(Task { @MainActor in
                    do throws(AppsClientError) {
                        try await apps.client.set(appID, .hide(hidden), origin: origin)
                        return nil
                    } catch {
                        return ActionWorkFailure(error.description)
                    }
                })
            })
        }
        // `app.open` (sidebar item, palette, CLI `app open <id> [--command <id>]`); without an app, a palette page lists them.
        registry.bind("app.open", run: { invocation in
            let appID = invocation["app"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !appID.isEmpty else {
                return services.palette.show(page: AppCommandPalette.page(services), relativeTo: context.activeWindow?.window)
            }
            let command = invocation["command"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let work: ActionWork?
            do throws(AppsServiceError) {
                work = try services.apps.openApp(appID, command: command, focus: invocation.allowsViewChange, origin: invocation.origin)
            } catch {
                throw Self.failure(error)
            }
            // A local development app's pane shows in this caller's masked captures, new or already open (AppPaneCaptureOwnership).
            services.apps.appPaneOwners.claim(appID: appID, for: invocation)
            if let work { registry.track(work) }
        })
        // The root palette lists "Open <App>" and the commands of visible apps.
        services.palette.sources.extraProviders.append(AsyncPaletteProvider(id: "apps", showsItemsForEmptyQuery: false) { [weak services] in
            guard let services, !services.registry.disabledFeatures.contains(.apps) else { return [] }
            return AppCommandPalette.rootItems(services)
        })
        services.palette.sources.actionPages["app.command.run"] = { [weak services] in services.map(AppCommandPalette.page) }
        // `contributes.menus`: app rows in the workspace row, tab and terminal menus, each running `app.menu.run`.
        services.apps.client.installMenuRows(in: registry)
        registry.bind("app.command.run", run: { invocation in
            let appID = invocation["app"]?.stringValue ?? ""
            let commandID = invocation["command"]?.stringValue ?? ""
            guard !appID.isEmpty || !commandID.isEmpty else {
                return services.palette.show(page: AppCommandPalette.page(services), relativeTo: context.activeWindow?.window)
            }
            if let reason = services.apps.client.unavailableReason { throw Self.unavailable(reason) }
            let entries = AppCommandPalette.entries(services.apps, origin: invocation.origin)
            guard let entry = entries.first(where: { $0.app.id == appID && $0.matches(commandID) }) else {
                throw ActionFailure(message: RefusalStrings.text("refusal.app.unknown", "No installed app with that id."))
            }
            registry.track(AppCommandPalette.run(entry, services: services, origin: invocation.origin))
        })
        for (id, hidden) in [("app.hide", true), ("app.unhide", false)] as [(ActionID, Bool)] { bindHidden(id, hidden) }
        registry.bindEffect("app.reloadCustomViews", requires: nil, effect: { _ in // the error card's Reload, for every local app
            if let reason = services.apps.client.unavailableReason { throw Self.unavailable(reason) }
            services.apps.client.reloadLocalApps(); return .done
        })
        // Install and remove (CLI `cmux apps install|remove [--deploy <target>]`, palette, MCP): the
        // App Store's consent card (AppsStoreChange); only the person's click makes it the user's.
        for (id, kind) in [("app.install", AppsStoreChange.Kind.install), ("app.remove", .remove)] as [(ActionID, AppsStoreChange.Kind)] {
            registry.bindEffect(id, requires: nil, effect: { invocation in
                if let reason = services.apps.client.unavailableReason { throw Self.unavailable(reason) }
                let change = AppsStoreChange(kind: kind, app: invocation["app"]?.stringValue ?? "", deploy: invocation["deploy"]?.stringValue)
                guard !change.app.isEmpty else {
                    services.apps.showStore(tab: kind == .install ? .discover : .installed, focus: invocation.allowsViewChange)
                    return .done
                }
                let provider = PageFactory(services: services).appsStoreProvider()
                provider.anchor = { [weak services] in services?.windows.active?.window?.contentView }
                // action-wait-allow: the consent card shows at once; the change exists only after the person confirms
                return .waiting(.daemonEcho) { Self.failure(await change.send(through: provider)) }
            })
        }
    }

    /// The refusal of a store change that did not commit, nil when it did.
    static func failure(_ outcome: AppsStoreChange.Outcome) -> ActionWorkFailure? {
        switch outcome {
        case .done: nil
        case .declined: ActionWorkFailure(RefusalStrings.text("refusal.app.declined", "Nothing changed: the request was declined on the confirmation card."))
        case .unknownApp: ActionWorkFailure(RefusalStrings.text("refusal.app.notListed", "No app with that id in the App Store."))
        case .refused(let code, let message): ActionWorkFailure(log: "\(code): \(message)")
        }
    }

    /// Why an app action cannot run while the supervisor is unreachable.
    static func unavailable(_ reason: AppsUnavailableReason) -> ActionFailure {
        ActionFailure(message: reason.text)
    }

    /// `app.open`'s refusal: the unavailable reason, else why this app did not open.
    static func failure(_ error: AppsServiceError) -> ActionFailure {
        switch error {
        case .unavailable(let reason): unavailable(reason)
        case .unknownApp: ActionFailure(message: RefusalStrings.text("refusal.app.unknown", "No installed app with that id."))
        case .disabled: ActionFailure(message: RefusalStrings.text("refusal.app.disabled", "This app is turned off. Turn it on in the App Store."))
        case .noPage: ActionFailure(message: RefusalStrings.text("refusal.app.noPage", "This app has no page to open."))
        case .noWindow, .noPane: ActionFailure(message: RefusalStrings.text("refusal.app.noWindow", "Open a cmux window or pane first, then open the app."))
        case .needsFocus: ActionFailure(message: RefusalStrings.text("refusal.app.needsFocus", "The app pane would stay hidden. Run again with --focus to show it."))
        case .unknownCommand: ActionFailure(message: RefusalStrings.text("refusal.app.unknownCommand", "This app has no command with that id."))
        case .notDeployed: ActionFailure(message: RefusalStrings.text("refusal.app.notDeployed", "This app is not running yet. Install it with a deploy target, for example: cmux apps install <app> --deploy self-hosted:<host>."))
        }
    }
}
