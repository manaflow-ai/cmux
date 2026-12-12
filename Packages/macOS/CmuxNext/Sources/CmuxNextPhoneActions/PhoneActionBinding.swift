public import CmuxNextActions
public import CmuxNextPhone
import Foundation

/// How a phone action runs (`phone.*`, PhoneActionCatalog): tracked work over the one ``PhoneService``, under iPhone
/// Use's rules (``PhoneAgentGate``), so a CLI or MCP run answers when it is done and gets its failure.
@MainActor
public struct PhoneActionBinding {
    public init() {}
    /// Binds `id` to work that answers nothing.
    public static func work(_ id: ActionID, into registry: ActionRegistry, phones: @escaping @MainActor () -> PhoneService,
                            _ body: @escaping @MainActor (ActionInvocation, PhoneService) async throws -> Void) {
        // action-wait-allow: a phone action is the phone's answer (a tap, a screenshot over USB or Bluetooth); no local stand-in exists
        registry.bind(id, invoke: { invocation in
            let phones = phones()
            // task-owner: the action run; a capturing caller (CLI, MCP) awaits it through the registry.
            registry.track(Task { @MainActor in
                do {
                    try await PhoneAgentGate.run(id, invocation, phones) { try await body(invocation, phones) }
                    return nil
                } catch {
                    let failure = Self.failure(error)
                    registry.refuse(failure.message)
                    return failure
                }
            })
        })
    }

    /// Binds `id` to work that answers fields (`action.run` `result`).
    public static func answer(_ id: ActionID, into registry: ActionRegistry, phones: @escaping @MainActor () -> PhoneService,
                              _ body: @escaping @MainActor (ActionInvocation, PhoneService) async throws -> [String: ActionResultValue]) {
        // action-wait-allow: a phone action is the phone's answer (a tap, a screenshot over USB or Bluetooth); no local stand-in exists
        registry.bind(id, invoke: { invocation in
            let phones = phones()
            // task-owner: the action run; a capturing caller awaits it through the registry.
            registry.track(result: Task { @MainActor in
                do {
                    return .success(try await PhoneAgentGate.run(id, invocation, phones) { try await body(invocation, phones) })
                } catch {
                    let failure = Self.failure(error)
                    registry.refuse(failure.message)
                    return .failure(failure)
                }
            })
        })
    }

    /// A phone action's failure: an iPhone Use refusal carries its code (`iphone_use_off`, `phone_never_allowed`,
    /// `approval_denied`) so the `ip_*` tools tell the agent to stop rather than retry.
    public static func failure(_ error: any Error) -> ActionWorkFailure {
        let phone = error as? PhoneError
        let reason = phone?.description ?? String(describing: error)
        if let code = phone?.code { return ActionWorkFailure(code: code, reason: reason) }
        return ActionWorkFailure(stringLiteral: reason)
    }
}

/// The arguments phone actions share.
public struct PhoneActionArgs {
    public init() {}
    /// A required number argument (sent as a string so points may have fractions).
    public static func number(_ invocation: ActionInvocation, _ name: String) throws -> Double {
        guard let text = invocation[name]?.stringValue ?? invocation[name]?.intValue.map(String.init), let value = Double(text), value.isFinite else {
            throw PhoneError.unreadable(what: name)
        }
        return value
    }

    /// An optional number argument; nil when absent or not a finite number.
    public static func optionalNumber(_ invocation: ActionInvocation, _ name: String) -> Double? {
        guard invocation[name] != nil else { return nil }
        return try? number(invocation, name)
    }

    /// The phone named by `device` (`sim:<udid>`, `dev:<udid>`, or a name), else the default.
    @MainActor
    public static func device(_ invocation: ActionInvocation, _ phones: PhoneService) async throws -> PhoneDevice {
        guard let text = invocation["device"]?.stringValue, !text.isEmpty else { return try await phones.defaultDevice() }
        if let id = PhoneDeviceID(text) { return try await phones.device(id) }
        if phones.devices.isEmpty { try await phones.reload() }
        guard let named = phones.devices.first(where: { $0.name.caseInsensitiveCompare(text) == .orderedSame }) else {
            throw PhoneError.unknownDevice(text)
        }
        return named
    }

    /// Where a tap-like action touches: `x`,`y`, else the center of `element` in the phone's accessibility tree. An
    /// agent's element tap also draws the tab's ripple there.
    @MainActor
    public static func point(_ invocation: ActionInvocation, _ phones: PhoneService, _ id: PhoneDeviceID) async throws -> PhonePoint {
        if invocation["x"] != nil || invocation["y"] != nil {
            return PhonePoint(x: try number(invocation, "x"), y: try number(invocation, "y"))
        }
        guard let element = invocation["element"]?.stringValue, !element.isEmpty else { throw PhoneError.unreadable(what: "x and y, or element") }
        let tree = try await phones.accessibilityTree(id)
        guard let found = PhoneElementLookup.find(element, in: tree) else {
            throw PhoneError.unreadable(what: "the element \(element) (read the screen again with phone.ui)")
        }
        let center = found.frame.center
        if let agent = PhoneAgentGate.agent(invocation), let device = phones.devices.first(where: { $0.id == id }) {
            phones.iPhoneUse.noteAction(id, phoneName: device.name, agent: agent, touch: center)
        }
        return center
    }
}

/// Finds an element of a phone's accessibility tree by what `phone.ui` shows: its index in the depth-first list
/// (`12` or `e12`), its accessibility identifier, else its label or value (case-insensitive, exact).
public struct PhoneElementLookup {
    public init() {}
    public static func find(_ key: String, in tree: PhoneElement) -> PhoneElement? {
        let all = tree.flattened
        let trimmed = key.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.hasPrefix("e") ? String(trimmed.dropFirst()) : trimmed
        if let index = Int(digits), all.indices.contains(index) { return all[index] }
        if let byID = all.first(where: { !$0.identifier.isEmpty && $0.identifier == trimmed }) { return byID }
        func same(_ text: String) -> Bool { !text.isEmpty && text.caseInsensitiveCompare(trimmed) == .orderedSame }
        return all.first { same($0.label) } ?? all.first { same($0.value) }
    }
}
