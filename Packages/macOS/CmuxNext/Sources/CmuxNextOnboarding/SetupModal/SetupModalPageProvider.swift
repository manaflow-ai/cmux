import CmuxNextBrowserImport
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages
import CmuxNextSettings
import Foundation

/// PageProvider backing the standalone Checklist Rail Onboarding Modal (`cmux.onboarding.`).
/// Returns `setupModal: true` on `cmux.onboarding.state` so `webviews/src/pages/onboarding/main.tsx`
/// mounts the dedicated Checklist Rail UI separately from Demo (`immersive: true`) and classic windows.
@MainActor
final class SetupModalPageProvider: PageProvider {
    private let state: SetupModalState
    private var spentGesture: TimeInterval?

    init(state: SetupModalState) {
        self.state = state
    }

    private struct Payload: Encodable, Equatable {
        let setupModal = true
        let tracksBackdropEdits = true
        let upgradingClassic: Bool
        let canSwitchToClassic: Bool
        let switchingToClassic: Bool
        let classicMessage: String?
        let classicRestoreProgress: ClassicImportProgressWire?
        let safariHelperAvailable: Bool
        let step: String
        let completedSteps: [String]
        let completedCount: Int
        let totalSteps: Int
        let isPeekingWorkspace: Bool
        let launchAtLogin: Bool
        let mobileQRURL: String
        let mobileQRDataURI: String?
        var chromeStyle: String
        var textSize: Double?
        var appearanceOpID: String?
        let importer: OnboardingPageState.Importer
        let computerUse: OnboardingPageState.ComputerUse
        var makeItYours: OnboardingPageState.MakeItYours

        // Compare the rest of the snapshot, including any thumbnails that
        // finished loading during a click. Only omit data the page already has.
        func appearanceChange(from previous: Payload, includeBackdrop: Bool) -> JSONValue? {
            var updated = previous
            updated.chromeStyle = chromeStyle
            updated.textSize = textSize
            updated.appearanceOpID = appearanceOpID
            updated.makeItYours.density = makeItYours.density
            if includeBackdrop {
                updated.makeItYours.background = makeItYours.background
                updated.makeItYours.material = makeItYours.material
            }
            guard updated == self else { return nil }
            var change: [String: JSONValue] = [
                "chromeStyle": .string(chromeStyle),
                "density": .string(makeItYours.density),
                "textSize": textSize.map(JSONValue.number) ?? .null,
            ]
            if let appearanceOpID { change["appearanceOpID"] = .string(appearanceOpID) }
            if includeBackdrop {
                change["background"] = makeItYours.background.map(JSONValue.string) ?? .null
                change["material"] = makeItYours.material.map(JSONValue.string) ?? .null
            }
            return ["setupAppearance": .object(change)]
        }
    }

    private struct ClassicImportProgressWire: Encodable, Equatable {
        let fraction: Double
        let handled: Int
        let total: Int

        init(_ progress: ClassicImportProgress) {
            fraction = progress.fraction
            handled = progress.handled
            total = progress.total
        }
    }

    private func makePayload() -> Payload {
        let model = state.model
        return Payload(
            upgradingClassic: state.upgradingClassic,
            canSwitchToClassic: state.upgradingClassic && state.onSwitchToClassic != nil,
            switchingToClassic: state.switchingToClassic,
            classicMessage: state.classicMessage,
            classicRestoreProgress: state.classicRestoreProgress.map(ClassicImportProgressWire.init),
            safariHelperAvailable: model.services.safariImportHelperURL != nil,
            step: state.step.rawValue,
            completedSteps: SetupModalStep.allCases.filter(state.isStepCompleted).map(\.rawValue),
            completedCount: state.completedCount,
            totalSteps: SetupModalStep.allCases.count,
            isPeekingWorkspace: state.isPeekingWorkspace,
            launchAtLogin: state.launchAtLogin,
            mobileQRURL: state.mobileQRURL,
            mobileQRDataURI: state.mobileQRDataURI,
            chromeStyle: model.makeItYours.choices.chromeStyle.rawValue,
            textSize: model.makeItYours.choices.textSize,
            appearanceOpID: state.appearanceOpID,
            importer: OnboardingPageState.importer(model.importer, state.images),
            computerUse: OnboardingPageState.computerUse(model.computerUse, state.images),
            makeItYours: OnboardingPageState.makeItYours(model.makeItYours, selectedWorkStyle: state.selectedWorkStyle)
        )
    }

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        if op == "cmux.onboarding.state" { return try Self.encode(makePayload()) }
        if op == "cmux.onboarding.focused" {
            state.windowBecameKey()
            return [:]
        }
        guard Self.isReadOnlyOrNav(op) || verifyGesture(context) else {
            throw PageError(code: PageNativeOp.userOnlyCode, message: "\(op) requires a direct user click or key")
        }
        // No import or preference writes before the person chooses to start setup.
        switch op {
        case "cmux.onboarding.setup.begin":
            await state.beginSetup()
        case "cmux.onboarding.setup.switchToClassic":
            await state.requestClassic()
        case "cmux.onboarding.setup.skipAll", "cmux.onboarding.setup.close":
            state.dismiss(completed: false)
        default:
            guard !state.upgradingClassic else { throw PageError.unknownOp(op) }
            try perform(op, params, opid: context.opid)
        }
        return [:]
    }

    func subscribe(
        _ stream: String,
        filter: JSONValue,
        context: PageCallContext,
        onEvent: @escaping @MainActor (JSONValue) -> Void
    ) async throws -> PageSubscription {
        guard stream == "cmux.onboarding.changed" else { throw PageError.unknownOp(stream) }
        let compact = filter["setupAppearance"]?.boolValue == true
        let includeBackdrop = filter["setupBackdrop"]?.boolValue == true
        // task-owner: follows SetupModalState and OnboardingModel; cancelled by PageSubscription.
        let task = Task { [weak self] in
            var previous: Payload?
            for await payload in ObservationStream({ [weak self] in self?.makePayload() }) {
                guard !Task.isCancelled else { return }
                guard let payload else { continue }
                let change = previous.flatMap { payload.appearanceChange(from: $0, includeBackdrop: includeBackdrop) }
                guard let json = change ?? (try? Self.encode(payload)) else { continue }
                if compact { previous = payload }
                onEvent(json)
            }
        }
        return PageSubscription { task.cancel() }
    }

    private static func isReadOnlyOrNav(_ op: String) -> Bool {
        switch op {
        case "cmux.onboarding.setup.selectStep",
             "cmux.onboarding.setup.togglePeek",
             "cmux.onboarding.setup.back",
             "cmux.onboarding.setup.skipStep",
             "cmux.onboarding.setup.close",
             "cmux.onboarding.setup.skipAll":
            return true
        default:
            return false
        }
    }

    private func verifyGesture(_ context: PageCallContext) -> Bool {
        guard context.userGesture, let event = context.gestureEvent, event != spentGesture else { return false }
        spentGesture = event
        return true
    }

    private func perform(_ op: String, _ params: JSONValue, opid: String?) throws {
        let importer = state.model.importer
        let makeItYours = state.model.makeItYours
        switch op {
        case "cmux.onboarding.setup.selectStep":
            guard let raw = params["step"]?.stringValue, let target = SetupModalStep(rawValue: raw) else {
                throw PageError.invalidParams("unknown setup step")
            }
            state.selectStep(target)
        case "cmux.onboarding.setup.next":
            state.advancePrimary()
        case "cmux.onboarding.setup.back":
            state.goBack()
        case "cmux.onboarding.setup.skipStep":
            state.skipStep()
        case "cmux.onboarding.setup.togglePeek":
            let next = params["peeking"]?.boolValue ?? !state.isPeekingWorkspace
            state.setPeekingWorkspace(next)
        case "cmux.onboarding.setup.toggleLaunchAtLogin":
            state.toggleLaunchAtLogin()
        case "cmux.onboarding.import.toggleProfile":
            importer.toggle(try requireProfile(params))
        case "cmux.onboarding.import.toggleKind":
            guard let raw = params["kind"]?.stringValue, let kind = ImportDataKind(rawValue: raw) else {
                throw PageError.invalidParams("unknown kind")
            }
            importer.toggle(kind)
        case "cmux.onboarding.import.toggleKeepInSync":
            importer.toggleKeepInSync()
        case "cmux.onboarding.import.setTarget":
            importer.setTarget(params["target"]?.stringValue, for: try requireProfile(params))
        case "cmux.onboarding.import.askAccess":
            let raw = try requireString(params, "browser")
            guard let browser = importer.awaitingAccess.first(where: { $0.rawValue == raw }) else {
                throw PageError.invalidParams("unknown browser")
            }
            guard state.step == .importData else { return }
            importer.askAccess(browser, showExplainer: false)
        case "cmux.onboarding.import.openFullDiskAccess":
            state.openSafariFullDiskAccess()
        case "cmux.onboarding.import.start":
            importer.start()
        case "cmux.onboarding.import.skipPasswords":
            importer.skipPasswords()
        case "cmux.onboarding.import.backFromConsent":
            importer.backFromConsent()
        case "cmux.onboarding.import.fromFiles":
            importer.importFromFiles()
        case "cmux.onboarding.import.passwordsCSV":
            importer.importPasswordsFromCSV()
        case "cmux.onboarding.import.redetect":
            importer.redetect()
        case "cmux.onboarding.computerUse.allow":
            guard let raw = params["pane"]?.stringValue, let pane = ComputerUsePermissionPane(rawValue: raw) else {
                throw PageError.invalidParams("unknown pane")
            }
            state.model.computerUse.personAllows(pane)
        case "cmux.onboarding.computerUse.restart":
            state.model.computerUse.restart()
        case "cmux.onboarding.makeItYours.workStyle":
            guard let raw = params["value"]?.stringValue, let style = WorkStyle(rawValue: raw) else {
                throw PageError.invalidParams("unknown workStyle")
            }
            state.selectWorkStyle(style)
        case "cmux.onboarding.makeItYours.chromeStyle":
            guard let raw = params["value"]?.stringValue, let style = ChromeStyle(rawValue: raw) else {
                throw PageError.invalidParams("unknown chromeStyle")
            }
            makeItYours.setChromeStyle(style)
            state.appearanceOpID = opid
        case "cmux.onboarding.makeItYours.density":
            guard makeItYours.setDensity(try requireString(params, "value")) else {
                throw PageError.invalidParams("unknown density")
            }
            state.appearanceOpID = opid
        case "cmux.onboarding.makeItYours.textSize":
            let points = params["value"]?.doubleValue
            guard makeItYours.setTextSize(points) else {
                throw PageError.invalidParams("invalid textSize")
            }
            state.appearanceOpID = opid
        case "cmux.onboarding.makeItYours.background":
            guard makeItYours.setBackground(params["id"]?.stringValue) else {
                throw PageError.invalidParams("unknown background")
            }
            state.appearanceOpID = opid
        case "cmux.onboarding.makeItYours.opacity":
            guard let value = params["value"]?.doubleValue, makeItYours.setOpacity(value) else {
                throw PageError.invalidParams("opacity must be 0...1")
            }
        case "cmux.onboarding.makeItYours.material":
            guard let raw = params["value"]?.stringValue, let mat = FirstRunMaterial(rawValue: raw) else {
                throw PageError.invalidParams("unknown material")
            }
            makeItYours.setMaterial(mat)
            state.appearanceOpID = opid
        default:
            throw PageError.unknownOp(op)
        }
    }

    private func requireString(_ params: JSONValue, _ key: String) throws -> String {
        guard let value = params[key]?.stringValue else { throw PageError.invalidParams("\(key) is required") }
        return value
    }

    private func requireProfile(_ params: JSONValue) throws -> BrowserSourceProfile {
        let id = try requireString(params, "id")
        guard let profile = state.model.importer.profiles.first(where: { $0.id == id }) else {
            throw PageError.invalidParams("unknown profile")
        }
        return profile
    }

    private static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }
}
