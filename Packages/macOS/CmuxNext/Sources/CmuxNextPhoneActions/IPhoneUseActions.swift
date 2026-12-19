public import AppKit
public import CmuxNextActions
import CmuxNextCompat
public import CmuxNextPhone

/// iPhone Use's phone actions (plans/cmux-next/iphone-use.md): the gestures and keys agents need beyond tap and
/// swipe, a phone's status, the answer to an approval question, Stop, and Settings' saved approvals.
@MainActor
public struct IPhoneUseActions {
    public init() {}
    /// Wires iPhone Use once at launch: the setting the rules read, the approval card, the drivers, the saved
    /// approvals, and `activityChanged` (the menu bar's list) whenever the driven phones change.
    /// `window`: the cmux window in front, which the approval card shows over (``IPhoneUseApprovalPrompt``).
    public static func wire(_ phones: PhoneService, mode: @escaping @MainActor () -> IPhoneUseMode,
                            window: @escaping @MainActor () -> NSWindow? = { nil },
                            activityChanged: @escaping @MainActor () -> Void) {
        let use = phones.iPhoneUse
        use.mode = mode
        // The session's question closures own the card for the app's life.
        IPhoneUseApprovalPrompt(window: window).follow(use)
        phones.drivers.registerBuiltIns()
        // task-owner: the app's life; reads the saved approvals once.
        Task { await use.loadSaved() }
        // task-owner: the app's life; follows which phones agents drive.
        Task {
            for await _ in ObservationStream({ use.activity.keys.map(\.description).sorted() }) { activityChanged() }
        }
    }

    /// Binds iPhone Use's actions: gestures and keys beyond tap and swipe, a phone's status, the person's answer,
    /// Stop and Forget.
    /// `personBacksPage`: whether the person's own input backs a run from a page now (Settings' Forget).
    public static func bind(into registry: ActionRegistry, phones current: @escaping @MainActor () -> PhoneService,
                            personBacksPage: @escaping @MainActor () -> Bool = { false }) {
        func work(_ id: ActionID, _ body: @escaping @MainActor (ActionInvocation, PhoneService) async throws -> Void) {
            PhoneActionBinding.work(id, into: registry, phones: current, body)
        }
        func answer(_ id: ActionID, _ body: @escaping @MainActor (ActionInvocation, PhoneService) async throws -> [String: ActionResultValue]) {
            PhoneActionBinding.answer(id, into: registry, phones: current, body)
        }
        let device = PhoneActionArgs.device, point = PhoneActionArgs.point
        let number = PhoneActionArgs.number, optionalNumber = PhoneActionArgs.optionalNumber
        work("phone.doubleTap") { invocation, phones in
            let id = try await device(invocation, phones).id
            try await phones.send(.doubleTap(try await point(invocation, phones, id)), to: id)
        }
        work("phone.longPress") { invocation, phones in
            let id = try await device(invocation, phones).id
            let seconds = optionalNumber(invocation, "seconds") ?? 1.0
            try await phones.send(.longPress(try await point(invocation, phones, id), seconds: seconds), to: id)
        }
        work("phone.swipe") { invocation, phones in
            let from = PhonePoint(x: try number(invocation, "fromX"), y: try number(invocation, "fromY"))
            let to = PhonePoint(x: try number(invocation, "toX"), y: try number(invocation, "toY"))
            let seconds = invocation["seconds"]?.stringValue.flatMap(Double.init) ?? 0.3
            try await phones.send(.swipe(from: from, to: to, seconds: seconds), to: try await device(invocation, phones).id)
        }
        work("phone.drag") { invocation, phones in
            let from = PhonePoint(x: try number(invocation, "fromX"), y: try number(invocation, "fromY"))
            let to = PhonePoint(x: try number(invocation, "toX"), y: try number(invocation, "toY"))
            let seconds = optionalNumber(invocation, "seconds") ?? 0.5
            let hold = optionalNumber(invocation, "hold") ?? 0
            try await phones.send(.drag(from: from, to: to, seconds: seconds, hold: hold), to: try await device(invocation, phones).id)
        }
        work("phone.key") { invocation, phones in
            try await phones.send(try keyInput(invocation), to: try await device(invocation, phones).id)
        }
        answer("phone.status") { invocation, phones in
            try await status(invocation, phones)
        }
        // The person's answer to a question (the CLI, a script the person runs). SECURITY: never an agent's: an agent
        // could otherwise approve its own request.
        registry.bindEffect("phone.approve", effect: { invocation in
            guard PhoneAgentGate.mayAnswer(invocation) else { return .refused(IPhoneUseStrings.agentsCannotApprove) }
            guard let request = invocation["request"]?.stringValue,
                  let decision = invocation["decision"]?.stringValue.flatMap(IPhoneUseAnswer.init(wire:)) else {
                return .refused(PhoneError.unreadable(what: "the request and decision").description)
            }
            return current().iPhoneUse.answer(request, decision) ? .done : .refused(IPhoneUseStrings.noSuchRequest)
        })
        // Stop: agents take no further action on the phone (`device`; none: every phone) until the person allows it
        // again in its tab. Anyone may stop; only the person resumes.
        registry.bindEffect("phone.stopAgents", effect: { invocation in
            current().iPhoneUse.stop(invocation["device"]?.stringValue.flatMap(PhoneDeviceID.init))
            return .done
        })
        registry.bindEffect("phone.approval.forget", effect: { invocation in
            // SECURITY: from Settings' page only with the person's own click behind it.
            let fromPage = invocation.origin == .page && invocation.callerAgentSession == nil && personBacksPage()
            guard fromPage || PhoneAgentGate.mayAnswer(invocation) else { return .refused(IPhoneUseStrings.agentsCannotApprove) }
            guard let phone = invocation["phone"]?.stringValue, !phone.isEmpty else {
                return .refused(PhoneError.unreadable(what: "the phone").description)
            }
            current().iPhoneUse.forget(phone)
            return .done
        })
    }

    /// `phone.key`'s input: `key`, `modifiers` (`shift,command`) and `repeat`.
    static func keyInput(_ invocation: ActionInvocation) throws -> PhoneInput {
        guard let name = invocation["key"]?.stringValue, let key = PhoneKey(rawValue: name.lowercased()) else {
            throw PhoneError.unreadable(what: "the key (return, delete, escape, tab, space, up, down, left, right, home or end)")
        }
        let words = (invocation["modifiers"]?.stringValue ?? "").split(whereSeparator: { $0 == "," || $0 == "+" || $0 == " " }).map(String.init)
        guard let modifiers = PhoneKeyModifiers(names: words) else {
            throw PhoneError.unreadable(what: "the modifiers (shift, control, option, command)")
        }
        let count = invocation["repeat"]?.intValue ?? invocation["repeat"]?.stringValue.flatMap { Int($0) } ?? 1
        return .key(key, modifiers: modifiers, repeat: min(max(count, 1), PhoneKey.maxRepeat))
    }

    /// `phone.status`: one phone's state, screen, inputs, Bluetooth driver readiness, its connection (Cable or Bluetooth, and
    /// why) and what iPhone Use decides for it.
    @MainActor
    static func status(_ invocation: ActionInvocation, _ phones: PhoneService) async throws -> [String: ActionResultValue] {
        let device = try await PhoneActionArgs.device(invocation, phones)
        var result: [String: ActionResultValue] = [
            "device": .string(device.id.description), "name": .string(device.name), "model": .string(device.model),
            "os": .string(device.osVersion), "ready": .bool(device.state.isReady),
        ]
        if let points = try? await phones.backend.screenPoints(device.id) {
            result["screen"] = .object(["width": .double(points.x), "height": .double(points.y)])
        }
        if device.mode == .device {
            let readiness = await phones.drivers.refreshReadiness(device.id.raw)
            // The offered drivers alone (Cable, Bluetooth): the others are never registered in the app.
            result["drivers"] = .array(IPhoneDriverKind.offered.compactMap { kind in
                guard let state = readiness[kind] else { return nil }
                return .object(["driver": .string(kind.rawValue)].merging(driverFields(state)) { $1 })
            })
            // The driver input goes to: the one the connection setting names, else the first ready one (Cable first).
            let routed = await phones.drivers.routed(device.id.raw)
            if let kind = routed ?? IPhoneDriverKind.offered.first(where: { readiness[$0] == .ready }), readiness[kind] == .ready {
                result["driver"] = .string(kind.rawValue)
            }
            if let connection = await IPhoneConnectionAnswers.connection(device, phones) {
                result["connection"] = .object(IPhoneConnectionAnswers.fields(connection))
            }
        }
        // After the readiness read: a real phone's inputs follow its driver, and read before it they said "screenshot,
        // record" beside a ready Bluetooth driver on the first status after launch (iphone-use-preview15, 2026-12-18).
        result["inputs"] = .array(phones.capabilities(device).names.map(ActionResultValue.string))
        let use = phones.iPhoneUse
        let agent = PhoneAgentGate.agent(invocation)
        let decision = IPhoneUseRules.decide(mode: use.mode(), phone: device.id, access: .act, saved: use.saved,
                                             session: agent.map { use.sessionApprovals(of: $0) } ?? [])
        result["policy"] = .object(policyFields(decision, mode: use.mode(), stopped: use.isStopped(device.id)))
        return result
    }

    static func driverFields(_ readiness: IPhoneDriverReadiness) -> [String: ActionResultValue] {
        switch readiness {
        case .ready: ["state": .string("ready")]
        case .needsSetup(let step): ["state": .string("needs_setup"), "step": .string(step)]
        case .unavailable(let why): ["state": .string("unavailable"), "why": .string(why)]
        }
    }

    static func policyFields(_ decision: IPhoneUseDecision, mode: IPhoneUseMode, stopped: Bool) -> [String: ActionResultValue] {
        var fields: [String: ActionResultValue] = ["mode": .string(mode.rawValue), "stopped": .bool(stopped)]
        switch decision {
        case .allow: fields["decision"] = .string(stopped ? "deny" : "allow")
        case .ask(let remember):
            fields["decision"] = .string(stopped ? "deny" : "ask")
            fields["remember"] = .bool(remember)
        case .deny(let code, let message):
            fields["decision"] = .string("deny")
            fields["reason"] = .string(code)
            fields["message"] = .string(message)
        }
        if stopped, fields["reason"] == nil { fields["reason"] = .string("stopped_by_person") }
        return fields
    }
}
