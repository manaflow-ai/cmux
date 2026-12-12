import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextPhone
import CmuxNextPhoneActions
import CmuxNextSettings

/// The phone actions (PhoneActionCatalog): palette, `cmux phone ...` and the
/// `app_phone_*` MCP tools all run these, over the one ``PhoneService``.
/// Work that waits on simctl or devicectl is tracked, so a CLI or MCP run
/// answers when it is done and gets its failure.
enum PhoneHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        let page = PhonePageTab(phones: services.phones)
        services.pages.register(page) // at launch, so a restored tab finds it
        services.phones.feedbackSink = services.phoneFeedback
        IPhoneUseActions.wire(services.phones, mode: { [weak services] in
            CmuxNextPhone.IPhoneUseMode(rawValue: services?.settings?.snapshot.iphoneUse.mode.rawValue ?? "") ?? .approvedPhones
        }, activityChanged: { [weak services] in services?.menuBarExtra.iPhoneUseChanged() })
        IPhoneDriverWiring.register(services.phones, bluetooth: { [remote = services.cmuxRemote] in try await remote.iphoneBluetooth($0) },
                                    mirroring: { [remote = services.cmuxRemote] in try await remote.iphoneMirroring($0) })

        func work(_ id: ActionID, _ body: @escaping @MainActor (ActionInvocation, PhoneService) async throws -> Void) {
            PhoneActionBinding.work(id, into: registry, phones: { services.phones }, body)
        }

        work("phone.show") { invocation, phones in
            let device = try await device(invocation, phones)
            if page.view(showing: device.id) == nil { page.nextDevice = device.id }
            // One phone tab per window: an open tab switches to the named phone.
            let shown = services.pages.show(.phone, in: services.windows.active, focus: invocation.allowsViewChange)
            page.nextDevice = nil
            if shown == nil { throw PhoneError.unsupported(mode: device.mode, what: "a phone tab without a window") }
            page.anyView?.select(device.id)
        }
        work("phone.boot") { invocation, phones in
            try await phones.boot(try await device(invocation, phones).id)
        }
        /// Work that answers fields (`action.run` `result`), so the CLI and MCP get data back.
        func answer(_ id: ActionID, _ body: @escaping @MainActor (ActionInvocation, PhoneService) async throws -> [String: ActionResultValue]) {
            PhoneActionBinding.answer(id, into: registry, phones: { services.phones }, body)
        }

        answer("phone.screenshot") { invocation, phones in
            let device = try await device(invocation, phones)
            let file = invocation["path"]?.stringValue.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            let saved = try await phones.screenshot(device.id, to: file)
            if invocation.origin == .user { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(saved.path, forType: .string) }
            return await PhoneLookAnswers.screenshot(saved, device, phones)
        }
        answer("phone.list") { _, phones in
            let listed = try await phones.reload()
            let rows = listed.map { device -> [String: Any] in
                ["id": device.id.description, "name": device.name, "model": device.model, "os": device.osVersion,
                 "ready": device.state.isReady, "capabilities": phones.capabilities(device).names]
            }
            var result: [String: ActionResultValue] = ["count": .int(listed.count), "devices": .string(try json(rows))]
            let missing = await phones.missingTools.map(\.rawValue).sorted()
            if !missing.isEmpty { result["missing"] = .string(missing.joined(separator: ",")) }
            return result
        }
        work("phone.shutdown") { invocation, phones in
            try await phones.shutdown(try await device(invocation, phones).id)
        }
        work("phone.tap") { invocation, phones in
            let id = try await device(invocation, phones).id
            try await phones.send(.tap(try await point(invocation, phones, id)), to: id)
        }
        work("phone.type") { invocation, phones in
            try await phones.send(.text(invocation["text"]?.stringValue ?? ""), to: try await device(invocation, phones).id)
        }
        work("phone.button") { invocation, phones in
            guard let name = invocation["button"]?.stringValue, let button = PhoneButton(rawValue: name) else {
                throw PhoneError.unreadable(what: "the button name")
            }
            try await phones.send(.button(button), to: try await device(invocation, phones).id)
        }
        answer("phone.ui") { try await PhoneLookAnswers.tree($0, $1) } // each element with its id
        work("phone.appearance") { invocation, phones in
            guard let name = invocation["appearance"]?.stringValue, let appearance = PhoneAppearance(rawValue: name) else {
                throw PhoneError.unreadable(what: "the appearance")
            }
            try await phones.send(.appearance(appearance), to: try await device(invocation, phones).id)
        }
        work("phone.location") { invocation, phones in
            try await phones.send(.location(latitude: try number(invocation, "latitude"), longitude: try number(invocation, "longitude")),
                                  to: try await device(invocation, phones).id)
        }
        work("phone.locale") { invocation, phones in
            try await phones.send(.locale(invocation["locale"]?.stringValue ?? "en_US"), to: try await device(invocation, phones).id)
        }
        work("phone.install") { invocation, phones in
            guard let path = invocation["path"]?.stringValue else { throw PhoneError.unreadable(what: "the app path") }
            try await phones.send(.install(URL(fileURLWithPath: (path as NSString).expandingTildeInPath)), to: try await device(invocation, phones).id)
        }
        work("phone.launch") { invocation, phones in
            guard let app = invocation["app"]?.stringValue, !app.isEmpty else { throw PhoneError.unreadable(what: "the app id") }
            try await phones.send(.launch(app), to: try await device(invocation, phones).id)
        }
        work("phone.rotate") { invocation, phones in
            try await phones.rotate(try await device(invocation, phones).id)
        }
        work("phone.logs") { invocation, phones in
            let line = try await phones.logShellLine(try await device(invocation, phones).id)
            guard let pane = context.paneController(invocation) else {
                throw PhoneError.unsupported(mode: .simulator, what: "logs without a window")
            }
            pane.newTerminalTab(typing: line + "\r")
        }
        bindShortcuts(into: registry, context: context)
        // The pane menu's New Simulator Pane opens the phone tab (one model for both names).
        registry.bind("palette.newSimulatorPane", run: { invocation in registry.perform("phone.show", invocation: invocation) })
        work("phone.recordStart") { invocation, phones in
            try await phones.startRecording(try await device(invocation, phones).id)
        }
        work("phone.recordStop") { invocation, phones in
            _ = try await phones.stopRecording(notes: invocation["notes"]?.stringValue ?? "")
        }
        work("phone.sendFeedback") { invocation, phones in
            _ = try await phones.sendFeedback(notes: invocation["notes"]?.stringValue ?? "")
        }
        work("phone.openURL") { invocation, phones in
            guard let text = invocation["url"]?.stringValue, let url = URL(string: text), url.scheme != nil else {
                throw PhoneError.unsupported(mode: .simulator, what: "a URL without a scheme")
            }
            try await phones.send(.openURL(url), to: try await device(invocation, phones).id)
        }
        work("phone.paste") { invocation, phones in
            try await phones.send(.pasteboard(invocation["text"]?.stringValue ?? ""), to: try await device(invocation, phones).id)
        }
        IPhoneUseActions.bind(into: registry, phones: { services.phones }, personBacksPage: { [weak services] in services?.personInput.backsNow ?? false })
        bindSetupGuide(into: registry, services: services)
    }

    /// Set Up iPhone Use (`phone.setupGuide`) and the driver setting (`iphoneUse.driver`) the real-phone drivers
    /// follow. The guide window lives as long as the registry's handler.
    private static func bindSetupGuide(into registry: ActionRegistry, services: AppServices) {
        let phones = services.phones
        let guide = IPhoneSetupGuideWindow(phones: phones, host: .init(
            setDriver: { [weak services] setting in
                try await services?.settings?.setSetting(at: IPhoneUseSettings.driverPath, to: CmuxNextSettings.JSONValue.string(setting.rawValue), by: .user)
            },
            setUpComputerUse: { [weak registry] in
                _ = registry?.perform("palette.computerUse.setup", invocation: ActionInvocation(origin: .user))
            }))
        IPhoneSetupGuideActions.bind(into: registry, window: { guide })
        phones.openSetupGuide = { id in guide.show(id, key: true) }
        // task-owner: the app's life; the drivers read the person's choice on every call.
        Task { [weak services] in
            for await raw in ObservationStream({ services?.settings?.snapshot.iphoneUse.driver.rawValue ?? "auto" }) {
                phones.drivers.setting = IPhoneDriverSetting(rawValue: raw) ?? .auto
            }
        }
    }

    /// The phone tab's keyboard shortcuts (`simulatorFocused`, published while a phone tab has the
    /// keyboard): each drives the phone the targeted or focused phone tab shows. The phone is read
    /// at once, so a run with no phone tab is refused before any work starts.
    private static func bindShortcuts(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        func shortcut(_ id: ActionID, _ body: @escaping @MainActor (PhoneDeviceID, PhoneService) async throws -> Void) {
            registry.bind(id, run: { invocation in
                guard let device = focusedPhone(invocation, context) else { return }
                let phones = services.phones
                // task-owner: the action run; a capturing caller (CLI, MCP) awaits it through the registry.
                registry.track(Task { @MainActor in
                    do {
                        try await body(device, phones)
                        return nil
                    } catch {
                        let reason = (error as? PhoneError)?.description ?? String(describing: error)
                        registry.refuse(reason)
                        return ActionWorkFailure(stringLiteral: reason)
                    }
                })
            })
        }
        shortcut("simulatorHome") { try await $1.send(.button(.home), to: $0) }
        shortcut("simulatorRotateLeft") { try await $1.rotate($0, .left) }
        shortcut("simulatorRotateRight") { try await $1.rotate($0, .right) }
        shortcut("simulatorToggleAppearance") { try await $1.toggleAppearance($0) }
        shortcut("simulatorToggleSoftwareKeyboard") { try await $1.send(.softwareKeyboard, to: $0) }
    }

    /// The phone the targeted or focused phone tab shows; refuses (and returns nil) without one.
    static func focusedPhone(_ invocation: ActionInvocation, _ context: AppActionContext) -> PhoneDeviceID? {
        guard let pane = context.scope(invocation).pane, case .page(let view)? = pane.currentContent, view.page == .phone,
              let device = (view.content as? PhoneTabView)?.route.flatMap(PhoneDeviceID.init) else {
            return context.refuse(MiscHandlerStrings.noPhoneTab)
        }
        return device
    }

    // The shared argument readers (CmuxNextPhoneActions), named as the handlers above use them.
    static func number(_ invocation: ActionInvocation, _ name: String) throws -> Double { try PhoneActionArgs.number(invocation, name) }
    static func device(_ invocation: ActionInvocation, _ phones: PhoneService) async throws -> PhoneDevice { try await PhoneActionArgs.device(invocation, phones) }
    static func point(_ invocation: ActionInvocation, _ phones: PhoneService, _ id: PhoneDeviceID) async throws -> PhonePoint { try await PhoneActionArgs.point(invocation, phones, id) }

    static func json(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
}
