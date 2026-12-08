import CmuxNextCompat
public import CmuxNextPages
public import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// Host bridge for the unified draggable Add a Device & Pair Another Machine React sheet
/// (`cmux.addDevice.*`, webviews/src/pages/add-device/AddDeviceSheetPage.tsx).
///
/// SECURITY: Confirming an arrived machine (`cmux.addDevice.invite.confirm`) requires the person's
/// own HID-backed click (`PageCallContext/requirePerson`), spent once per gesture.
@MainActor
final class AddDevicePageProvider: PageProvider {
    static let changesStream = "cmux.addDevice.changes"

    let model: AddDeviceModel
    let inviteModel: PairInviteModel?
    var personBacksGesture: (@MainActor (TimeInterval) -> Bool)?
    var onReady: @MainActor (CGFloat) -> Void = { _ in }
    var onClose: @MainActor () -> Void = {}

    private var activeScreen: String = "home"
    private var canGoBackFromPair = false
    private var spentGesture: TimeInterval?
    private var cachedQR: (payload: String, dataUrl: String?)?
    private var listeners: [Int: @MainActor (JSONValue) -> Void] = [:]
    private var nextListener = 0
    private var modelWatch: Task<Void, Never>?
    private var candidateLoadTask: Task<Void, Never>?
    private var candidatesLoaded = false
    private let expiryTimer = DemandTimer(owner: "addDeviceSheet.expiry")
    var now: () -> Date = Date.init

    init(
        model: AddDeviceModel,
        inviteModel: PairInviteModel?,
        personBacksGesture: (@MainActor (TimeInterval) -> Bool)? = nil
    ) {
        self.model = model
        self.inviteModel = inviteModel
        self.personBacksGesture = personBacksGesture
        inviteModel?.onChange = { [weak self] in
            self?.scheduleExpiryIfNeeded()
            self?.notifyChanged()
        }
    }

    nonisolated deinit {
        modelWatch?.cancel()
        candidateLoadTask?.cancel()
    }

    // MARK: - Sheet lifecycle

    func openHome(way: AddDeviceWay?) {
        candidateLoadTask?.cancel()
        candidatesLoaded = false
        canGoBackFromPair = false
        model.prepareOpen(way: way)
        activeScreen = Self.screenName(for: model.screen)
        if activeScreen == "network" {
            startCandidateLoadIfNeeded()
        }
        notifyChanged()
    }

    func openPairInvite(fromHome: Bool) {
        canGoBackFromPair = fromHome
        activeScreen = "pair"
        inviteModel?.opened(again: false)
        scheduleExpiryIfNeeded()
        notifyChanged()
    }

    func sheetClosed() {
        candidateLoadTask?.cancel()
        candidateLoadTask = nil
        candidatesLoaded = false
        expiryTimer.cancel()
        model.closeCard()
        inviteModel?.closed()
    }

    // MARK: - PageProvider

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        switch op {
        case "cmux.addDevice.ready":
            if let height = params["height"]?.doubleValue, height > 0 {
                onReady(CGFloat(height))
            }
            return .null

        case "cmux.addDevice.state":
            return snapshotJSON()

        case "cmux.addDevice.close":
            onClose()
            return .null

        case "cmux.addDevice.navigate":
            guard let target = params["screen"]?.stringValue else {
                throw PageError.invalidParams("screen")
            }
            navigate(to: target)
            return .null

        case "cmux.addDevice.setPlatform":
            guard let raw = params["platform"]?.stringValue,
                  let platform = AddDevicePlatform(rawValue: raw) else {
                throw PageError.invalidParams("platform")
            }
            model.choose(platform)
            notifyChanged()
            return .null

        case "cmux.addDevice.copy":
            guard let target = params["target"]?.stringValue else {
                throw PageError.invalidParams("target")
            }
            let copied = copy(target: target)
            return .object(["ok": .bool(copied)])

        case "cmux.addDevice.submitCode":
            guard let code = params["code"]?.stringValue else {
                throw PageError.invalidParams("code")
            }
            _ = model.updatePairingCode(code)
            if model.submitPairingCode() {
                onClose()
                return .object(["ok": .bool(true)])
            }
            notifyChanged()
            return .object([
                "ok": .bool(false),
                "error": .string(model.pairingCodeError ?? AddDeviceStrings.codeInvalid),
            ])

        case "cmux.addDevice.addComputer":
            guard let address = params["address"]?.stringValue, !address.isEmpty else {
                throw PageError.invalidParams("address")
            }
            let name = params["name"]?.stringValue ?? address
            if let match = model.available.first(where: { $0.address == address }) {
                if model.perform(.pick(match)) { onClose() }
            } else {
                let candidate = DeviceListing.Available(name: name, address: address, os: "", mine: true)
                if model.perform(.pick(candidate)) { onClose() }
            }
            return .null

        case "cmux.addDevice.addByName":
            if model.perform(.otherComputer) { onClose() }
            return .null

        case "cmux.addDevice.installTailscale":
            _ = model.perform(.installTailscale)
            return .null

        case "cmux.addDevice.signIn":
            if model.perform(.signIn) { onClose() }
            return .null

        case "cmux.addDevice.invite.newCode":
            inviteModel?.newCode()
            scheduleExpiryIfNeeded()
            notifyChanged()
            return .null

        case "cmux.addDevice.invite.confirm":
            // SECURITY: approving an arrived machine requires the person's own HID-backed click.
            let refusal = PageError(
                code: PageNativeOp.userOnlyCode,
                message: PairInviteStrings.confirmNote
            )
            try context.requirePerson(
                on: PageDescriptor.addDevice.id,
                backs: personBacksGesture,
                refusal: refusal
            ) { [weak self] event in
                guard let self, self.spentGesture != event else { return false }
                self.spentGesture = event
                return true
            }
            let name = params["name"]?.stringValue
            let runChief = params["runChief"]?.boolValue
            inviteModel?.confirm(name: name, runChief: runChief)
            notifyChanged()
            return .object(["ok": .bool(true)])

        default:
            throw PageError.unknownOp(op)
        }
    }

    func subscribe(
        _ stream: String,
        filter: JSONValue,
        context: PageCallContext,
        onEvent: @escaping @MainActor (JSONValue) -> Void
    ) async throws -> PageSubscription {
        guard stream == Self.changesStream else { throw PageError.unknownOp(stream) }
        let id = nextListener
        nextListener += 1
        listeners[id] = onEvent
        startModelWatch()
        return PageSubscription { [weak self] in
            guard let self else { return }
            self.listeners[id] = nil
            if self.listeners.isEmpty {
                self.modelWatch?.cancel()
                self.modelWatch = nil
            }
        }
    }

    // MARK: - Navigation & actions

    private func navigate(to target: String) {
        switch target {
        case "home":
            if activeScreen == "pair" {
                inviteModel?.closed()
                expiryTimer.cancel()
            }
            canGoBackFromPair = false
            _ = model.perform(.back)
            activeScreen = "home"
        case "pair":
            if inviteModel != nil {
                canGoBackFromPair = true
                activeScreen = "pair"
                inviteModel?.opened(again: false)
                scheduleExpiryIfNeeded()
            } else if model.perform(.pairAnotherMachine) {
                onClose()
            }
        case "enterCode":
            _ = model.perform(.openCode)
            activeScreen = "enterCode"
        case "installNewDevice":
            _ = model.perform(.openInstall)
            activeScreen = "installNewDevice"
        case "network":
            model.choose(.network)
            activeScreen = "network"
            startCandidateLoadIfNeeded()
        default:
            break
        }
        notifyChanged()
    }

    private func copy(target: String) -> Bool {
        switch target {
        case "setup":
            _ = model.perform(.copyLine)
            return true
        case "primary":
            _ = model.perform(.copyPrimaryCommand)
            return true
        case "inviteCode":
            return inviteModel?.copy(.code) ?? false
        case "inviteLine":
            return inviteModel?.copy(.line) ?? false
        case "inviteInstall":
            return inviteModel?.copy(.installLine) ?? false
        default:
            return false
        }
    }

    private func startCandidateLoadIfNeeded() {
        guard !candidatesLoaded else { return }
        candidatesLoaded = true
        candidateLoadTask?.cancel()
        // task-owner: cancelled on sheet close or reopen.
        candidateLoadTask = Task { [weak self] in
            guard let self else { return }
            await self.model.loadCandidates()
            self.notifyChanged()
        }
    }

    private func startModelWatch() {
        guard modelWatch == nil else { return }
        let model = model
        let later = ObservationStream.current({ Self.modelFingerprint(model) }).later
        // task-owner: ends when the last page subscriber disconnects or provider deallocates.
        modelWatch = Task { [weak self] in
            for await _ in later {
                guard !Task.isCancelled, let self else { return }
                self.notifyChanged()
            }
        }
    }

    private func scheduleExpiryIfNeeded() {
        guard activeScreen == "pair", let inviteModel else {
            expiryTimer.cancel()
            return
        }
        if case let .showing(invite) = inviteModel.step(now: now()) {
            let left = invite.expiresAt.timeIntervalSince(now())
            expiryTimer.schedule(after: .milliseconds(Int(max(left, 0) * 1000) + 50)) { @MainActor [weak self] in
                self?.notifyChanged()
            }
        } else {
            expiryTimer.cancel()
        }
    }

    private func notifyChanged() {
        for listener in listeners.values {
            listener(.object([:]))
        }
    }

    // MARK: - Snapshot encoding

    private func snapshotJSON() -> JSONValue {
        let hosts: [JSONValue] = model.available.map { item in
            let detail = [item.os, item.fromSSHConfig ? "~/.ssh/config" : item.address]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return .object([
                "id": .string(item.id),
                "name": .string(item.name),
                "address": .string(item.address),
                "detail": .string(detail),
            ])
        }

        let isLoading: Bool
        let isUnavailable: Bool
        switch model.candidates {
        case .loading:
            isLoading = true
            isUnavailable = false
        case .loaded:
            isLoading = false
            isUnavailable = false
        case .unavailable:
            isLoading = false
            isUnavailable = true
        }

        var object: [String: JSONValue] = [
            "screen": .string(activeScreen),
            "canGoBackFromPair": .bool(canGoBackFromPair),
            "offersInvite": .bool(model.offersInvite),
            "signedOutCommand": .string(AddDevicePlatform.macOrLinux.setupLine ?? ""),
            "platform": .string(model.platform.rawValue),
            "candidatesLoading": .bool(isLoading),
            "candidatesUnavailable": .bool(isUnavailable),
            "hosts": .array(hosts),
            "canInstallTailscale": .bool(model.canInstallTailscale),
        ]
        if let setupLine = model.platform.setupLine {
            object["platformCommand"] = .string(setupLine)
        }
        if let error = model.pairingCodeError {
            object["pairingCodeError"] = .string(error)
        }
        if let problem = model.networkProblem {
            object["networkProblem"] = .string(problem)
        }
        if activeScreen == "pair", let inviteModel {
            object["invite"] = inviteJSON(inviteModel)
        }
        return .object(object)
    }

    private func inviteJSON(_ inviteModel: PairInviteModel) -> JSONValue {
        let step = inviteModel.step(now: now())
        switch step {
        case .minting:
            return .object(["kind": .string("minting")])
        case let .showing(invite):
            var fields: [String: JSONValue] = [
                "kind": .string("showing"),
                "code": .string(invite.displayCode),
                "line": .string(invite.line),
                "installLine": .string(invite.installLine),
                "expiresAtMs": .number(invite.expiresAt.timeIntervalSince1970 * 1000),
            ]
            if let qrDataUrl = qrDataURL(for: invite.qrPayload, qr: inviteModel.qr) {
                fields["qrDataUrl"] = .string(qrDataUrl)
            }
            return .object(fields)
        case .lookingUp:
            return .object(["kind": .string("lookingUp")])
        case let .review(_, found):
            return reviewJSON(kind: "review", found: found, approver: inviteModel.approver, error: nil)
        case let .approving(_, found):
            return reviewJSON(kind: "approving", found: found, approver: inviteModel.approver, error: nil)
        case let .approveFailed(_, found, reject):
            return reviewJSON(kind: "approveFailed", found: found, approver: inviteModel.approver, error: reject)
        case let .paired(name):
            return .object([
                "kind": .string("paired"),
                "machineName": .string(name),
            ])
        case .voided:
            return .object(["kind": .string("voided"), "message": .string(PairInviteStrings.voided)])
        case .expired:
            return .object(["kind": .string("expired"), "message": .string(PairInviteStrings.expired)])
        case .lost:
            return .object(["kind": .string("lost"), "message": .string(PairInviteStrings.lost)])
        case .signedOut:
            return .object(["kind": .string("signedOut"), "message": .string(PairInviteStrings.signedOut)])
        case let .failed(text):
            return .object(["kind": .string("failed"), "message": .string(text)])
        }
    }

    private func reviewJSON(kind: String, found: PairingCandidate, approver: ServerModel, error: String?) -> JSONValue {
        var fields: [String: JSONValue] = [
            "kind": .string(kind),
            "machineName": .string(found.name),
            "facts": .string(PairInviteCard.facts(found)),
            "words": .array(found.words.map(JSONValue.string)),
            "canApprove": .bool(approver.canApprove),
            "runChief": .bool(approver.approval.runChief),
        ]
        if let error {
            fields["error"] = .string(error)
        }
        return .object(fields)
    }

    private func qrDataURL(for payload: String, qr: (String) -> Data?) -> String? {
        if let cached = cachedQR, cached.payload == payload {
            return cached.dataUrl
        }
        let dataUrl = qr(payload).map { "data:image/png;base64,\($0.base64EncodedString())" }
        cachedQR = (payload, dataUrl)
        return dataUrl
    }

    private static func screenName(for screen: AddDeviceModel.Screen) -> String {
        switch screen {
        case .home: "home"
        case .enterCode: "enterCode"
        case .installNewDevice: "installNewDevice"
        case .network: "network"
        }
    }

    private static func modelFingerprint(_ model: AddDeviceModel) -> String {
        "\(model.screen)|\(model.offersInvite)|\(model.platform)|\(model.candidates)|\(model.pairingCodeError ?? "")"
    }
}
