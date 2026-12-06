import CmuxNextBrowser
import CmuxNextBrowserAutomation
import Foundation

/// A `BrowserPrompt` as the provider reports it to the host (`prompt.opened`'s `prompt`), and the host's answer
/// back. Fields only: what the agent is told and may answer is the host's rule (cmux-browser-host
/// `provider_prompts.rs`). Nothing secret crosses: no user name of a saved password, no email's code or link, no
/// list of the person's screens and windows.
nonisolated struct ProviderPromptWire {
    init() {}

    /// The prompt's fields, or nil for one the engine already reports to the agent: alert, confirm and prompt of
    /// a WebKit tab (the WebKit driver's `DialogBroker`), and every JavaScript dialog of a Chromium tab (its
    /// DevTools relay). A `popup` window's page is no tab either route drives, so its JavaScript dialogs cross too.
    static func wire(_ kind: BrowserPromptKind, engine: ProviderEngine, popup: Bool = false) -> DriverJSON? {
        switch kind {
        case .alert(let message): return popup ? .object(["kind": .string("alert"), "message": .string(message)]) : nil
        case .confirm(let message): return popup ? .object(["kind": .string("confirm"), "message": .string(message)]) : nil
        case .textInput(let message, let defaultText):
            guard popup else { return nil }
            var fields: [String: DriverJSON] = ["kind": .string("textInput"), "message": .string(message)]
            if let defaultText { fields["defaultText"] = .string(defaultText) }
            return .object(fields)
        case .beforeUnload(let isReload):
            return engine == .cef && !popup ? nil : .object(["kind": .string("beforeUnload"), "isReload": .bool(isReload)])
        case .permission(let permission):
            return .object(["kind": .string("permission"), "permission": .string(name(permission))])
        case .credentials(let host, let realm):
            var fields: [String: DriverJSON] = ["kind": .string("credentials"), "host": .string(host)]
            if let realm { fields["realm"] = .string(realm) }
            return .object(fields)
        case .openExternalApp(let app, let scheme):
            return .object(["kind": .string("openExternalApp"), "app": .string(app), "scheme": .string(scheme)])
        case .noAppForScheme(let scheme): return .object(["kind": .string("noAppForScheme"), "scheme": .string(scheme)])
        case .systemCaptureOff(let capture):
            let name = switch capture {
            case .camera: "camera"
            case .microphone: "microphone"
            case .screenRecording: "screenRecording"
            }
            return .object(["kind": .string("systemCaptureOff"), "capture": .string(name)])
        case .screenShareSources(let helper, _, _): return .object(["kind": .string("screenShareSources"), "helper": .string(helper)])
        case .helperCaptureOff(let helper, _): return .object(["kind": .string("helperCaptureOff"), "helper": .string(helper)])
        case .helperLocationOff(let helper, _): return .object(["kind": .string("helperLocationOff"), "helper": .string(helper)])
        case .savePassword(_, let update): return .object(["kind": .string("savePassword"), "update": .bool(update)])
        case .verificationOffer: return .object(["kind": .string("verificationOffer")])
        }
    }

    static func name(_ permission: BrowserPermissionKind) -> String {
        switch permission {
        case .camera: "camera"
        case .microphone: "microphone"
        case .cameraAndMicrophone: "cameraAndMicrophone"
        case .screenShare: "screenShare"
        case .automaticDownloads: "automaticDownloads"
        case .location: "location"
        case .clipboard: "clipboard"
        case .notifications: "notifications"
        }
    }

    /// The host's answer (`{kind, text?}`), after the host's policy chose it per kind. Never "always for the site",
    /// a password or a screen, whatever a host sends: those are refused here too.
    static func response(_ value: DriverJSON?) -> BrowserPromptResponse? {
        guard case .object(let fields)? = value, case .string(let kind)? = fields["kind"] else { return nil }
        switch kind {
        case "accept": return .accept
        case "cancel": return .cancel
        case "deny": return .deny
        case "allowOnce": return .allowOnce
        case "text":
            guard case .string(let text)? = fields["text"] else { return nil }
            return .text(text)
        default: return nil
        }
    }
}
