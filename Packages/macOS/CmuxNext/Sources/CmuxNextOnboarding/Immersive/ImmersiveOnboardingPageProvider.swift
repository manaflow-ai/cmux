import AppKit
import CmuxNextBrowserImport
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages
import CmuxNextSettings
import Foundation

/// Serves the transparent Vite-HMR immersive onboarding pages (`overlay`, `tourTop`, `tourBottom`)
/// directly from the live native `ImmersiveOnboardingState`, real models, and `OnboardingSoundEngine`.
@MainActor
final class ImmersiveOnboardingPageProvider: PageProvider {
    enum Surface: String, Sendable {
        case overlay
        case tourTop
        case tourBottom
    }

    private let state: ImmersiveOnboardingState
    private let surface: Surface
    private var encodedIcons: [String: String] = [:]
    private let importImages = OnboardingPageImages()

    init(state: ImmersiveOnboardingState, surface: Surface) {
        self.state = state
        self.surface = surface
    }

    private func payload() -> ImmersivePagePayload {
        // The Agents stage draws the card's own Agents list (webviews onboarding/AgentsStep.tsx) from the
        // card's own state: the same rows, Install, Sign In and in-place sign-in as Settings' harnesses.
        let agentsModel = state.model.agents
        let signIn = state.stage == .agents ? agentsModel.source?.onboardingSignIn?.state() : nil

        let curatedBackdrops: [(id: String?, name: String)] = [
            (nil, "None"),
            ("dahl-dresden-moonlight", "Moonlight"),
            ("roerich-himalayas", "Himalayas"),
            ("van-gogh-starry-night", "Starry Night"),
            ("friedrich-forest-moonlight", "Forest"),
            ("el-greco-view-of-toledo", "Toledo"),
        ]
        let backdropPayloads = curatedBackdrops.map { item -> ImmersivePagePayload.BackdropItem in
            let preview: String? = if let id = item.id, let thumb = state.backdropThumbnails[id] {
                dataURI(for: thumb, cacheKey: "bg:\(id)", side: 180)
            } else {
                nil
            }
            return .init(id: item.id, name: item.name, preview: preview)
        }

        let name = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let memberName = name.isEmpty ? "EXPLORER" : name.uppercased()

        let importerModel = state.model.importer
        let shouldSendImporter = state.stage == .importData
            || (state.stage == .permissions && importerModel.phase != .idle)
        let importerPayload: OnboardingPageState.Importer? = shouldSendImporter
            ? OnboardingPageState.importer(importerModel, importImages, installedBrowsersOnly: true)
            : nil

        let surfaceHex: String = {
            let c = ThemeScope.app.tokens.surfaceBackground.withAlpha(1).nsColor.usingColorSpace(.sRGB)
                ?? NSColor(srgbRed: 0.07, green: 0.075, blue: 0.09, alpha: 1) // colour-allow: approved immersive onboarding studio palette
            let r = Int(round(max(0, min(1, c.redComponent)) * 255))
            let g = Int(round(max(0, min(1, c.greenComponent)) * 255))
            let b = Int(round(max(0, min(1, c.blueComponent)) * 255))
            return String(format: "#%02x%02x%02x", r, g, b)
        }()

        return ImmersivePagePayload(
            immersive: true,
            surface: surface.rawValue,
            stage: state.stage.shortLabel,
            stageIndex: state.stage.rawValue,
            isExpandingFromSplash: state.isExpandingFromSplash,
            splashRealWindowReady: state.isSplashRealWindowReady,
            splashAudioReady: state.isSplashAudioReady,
            beat: state.tourBeat.rawValue,
            tourCounter: state.tourBeat.counter,
            tourTitle: state.tourBeat.title,
            tourSubtitle: state.tourBeat.subtitle,
            tourStatusHint: state.tourStatusHint,
            tourInteractiveComplete: state.tourBeatInteractiveComplete,
            tourAutoAdvance: state.tourAutoAdvanceEnabled,
            isCurrentBeatGated: state.isCurrentBeatGated,
            nextRequiredShortcutID: state.nextRequiredShortcutID,
            missingRequirementHint: state.missingRequirementHint,
            nudgeToken: state.nudgeToken,
            nudgeMessage: state.nudgeMessage,
            isMuted: state.isMuted,
            showDevBar: state.showDevBar,
            safeInsets: .init(
                top: Double(state.safeTopInset),
                bottom: Double(state.safeBottomInset),
                left: Double(state.safeLeftInset),
                right: Double(state.safeRightInset)
            ),
            showcaseRect: .init(
                x: Double(state.showcaseCSSRect.origin.x),
                y: Double(state.showcaseCSSRect.origin.y),
                width: Double(state.showcaseCSSRect.size.width),
                height: Double(state.showcaseCSSRect.size.height)
            ),
            splashWindowRect: .init(
                x: Double(state.splashWindowCSSRect.origin.x),
                y: Double(state.splashWindowCSSRect.origin.y),
                width: Double(state.splashWindowCSSRect.size.width),
                height: Double(state.splashWindowCSSRect.size.height)
            ),
            splashSidebarWidth: Double(state.splashSidebarWidth),
            splashSidebarMetrics: state.splashSidebarMetrics,
            splashTabBarHeight: Double(state.splashTabBarHeight),
            windowSurfaceColor: surfaceHex,
            memberName: memberName,
            detectedAgentCount: state.detectedAgentCount,
            appIcon: dataURI(for: state.appIcon, cacheKey: "appIcon", side: 152),
            computerUseIcon: state.computerUseIcon.flatMap { dataURI(for: $0, cacheKey: "cuIcon", side: 128) },
            splashReplayNonce: state.splashReplayNonce,
            agents: OnboardingPageState.agents(agentsModel, importImages),
            signInAccounts: signIn?.accounts ?? .null,
            signInReadiness: signIn?.readiness ?? .null,
            launchAtLogin: state.launchAtLogin,
            accessibilityGranted: state.effectiveAccessibilityGranted,
            screenRecordingGranted: state.effectiveScreenRecordingGranted,
            allPermissionsGranted: state.allPermissionsGranted,
            importer: importerPayload,
            importerCanStart: importerModel.canStart,
            importerFlowProgress: importerModel.explainerProgress,
            classicImport: .init(state.classicImport),
            workStyle: state.model.makeItYours.choices.workStyle.rawValue,
            density: state.model.makeItYours.choices.density,
            densities: state.model.makeItYours.densities.map { .init(id: $0.id, name: $0.name) },
            textSize: state.model.makeItYours.choices.textSize,
            background: state.model.makeItYours.choices.background,
            backgrounds: backdropPayloads,
            cues: OnboardingSoundEngine.Cue.allCases.map { .init(id: $0.rawValue, label: $0.label) },
            completedShortcuts: Array(state.completedShortcuts).sorted(),
            featureFlags: state.featureFlags,
            handoffWait: state.model.handoff.wait
        )
    }

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        if op == "cmux.onboarding.state" { return try Self.json(payload()) }
        if op == "cmux.onboarding.focused" {
            state.model.agents.refresh(recheck: true)
            if state.stage == .agents { await state.model.agents.source?.onboardingSignIn?.refresh() }
            if state.stage == .importData, state.model.importer.needsFullDiskAccess {
                state.model.importer.redetect()
            }
            return [:]
        }
        if let reply = try await agentsCall(op, params) { return reply }
        guard op == "cmux.onboarding.immersive" else { throw PageError.unknownOp(op) }
        let action = params["action"]?.stringValue ?? ""
        switch action {
        case "splashIntroMounted":
            state.notifySplashIntroMounted()
        case "splashRevealWindow":
            let alpha = params["alpha"]?.doubleValue ?? 1
            let durationMs = params["durationMs"]?.doubleValue ?? 280
            state.setSplashWindowAlpha(alpha, durationMs: durationMs)
        case "splashToggleSidebar":
            let visible = params["visible"]?.boolValue ?? true
            let animated = params["animated"]?.boolValue ?? true
            state.setSplashSidebarVisible(visible, animated: animated)
        case "scrubSplashTransition":
            let active = params["active"]?.boolValue ?? false
            let appVisible = params["appVisible"]?.boolValue ?? false
            let scaleProgress = params["scaleProgress"]?.doubleValue ?? 0
            let blankAlpha = params["blankAlpha"]?.doubleValue ?? 0
            let hudAlpha = params["hudAlpha"]?.doubleValue ?? 0
            let beat1Phase = params["beat1Phase"]?.intValue ?? -1
            state.scrubSplashTransition(
                active: active,
                appVisible: appVisible,
                scaleProgress: scaleProgress,
                blankAlpha: blankAlpha,
                hudAlpha: hudAlpha,
                beat1Phase: beat1Phase
            )
        case "beginTourFromSplash":
            state.beginTourFromSplash()
        case "goTo":
            if let stageName = params["stage"]?.stringValue, let stage = ImmersiveStage(name: stageName) {
                let beat = params["beat"]?.intValue.flatMap(TourBeat.init(rawValue:))
                state.goTo(stage: stage, beat: beat)
            } else if let idx = params["stageIndex"]?.intValue, let stage = ImmersiveStage(rawValue: idx) {
                let beat = params["beat"]?.intValue.flatMap(TourBeat.init(rawValue:))
                state.goTo(stage: stage, beat: beat)
            }
        case "advance":
            let force = params["force"]?.boolValue == true
            state.advance(respectGate: !force)
        case "nudgeContinue":
            state.triggerContinueNudge()
        case "goBack":
            state.goBack()
        case "setBeat":
            if let b = params["beat"]?.intValue, let beat = TourBeat(rawValue: b) {
                state.setTourBeat(beat)
            }
        case "replay":
            state.replayCurrentBeat()
        case "resetDemo":
            state.resetDemoState()
        case "toggleMute":
            state.toggleMute()
        case "toggleDevBar": state.showDevBar.toggle(); state.sound.play(.interact)
        case "toggleAuto":
            state.tourAutoAdvanceEnabled.toggle()
        case "toggleLaunchAtLogin":
            state.toggleLaunchAtLogin()
        case "allowPermission":
            if let raw = params["pane"]?.stringValue, let pane = ComputerUsePermissionPane(rawValue: raw) {
                state.sound.play(.interact)
                state.model.computerUse.personAllows(pane)
            }
        case "allowNextPermission":
            state.sound.play(.interact)
            if !state.model.computerUse.personAllowsNext() {
                state.model.computerUse.personAllows(.accessibility)
            }
        case "handoffReturn": state.model.handoff.returnToStage()
        case "cmuxSignIn": state.sound.play(.interact); state.model.account.signInToCmux() // Cloud screens, routed
        case "openBilling": state.sound.play(.interact); state.model.account.openBilling(plan: params["plan"]?.stringValue)
        case "simGrant":
            state.simulatePermissionGrant()
        case "importDetect":
            state.sound.play(.interact)
            state.model.importer.redetect()
        case "importStart":
            let importer = state.model.importer
            state.sound.play(.interact)
            if importer.explainingAccess != nil {
                importer.continueAccess()
            } else {
                if importer.canEditSelection {
                    let apps = Dictionary(importer.sources.map { ($0.browser, $0.appURL) }, uniquingKeysWith: { first, _ in first })
                    for profile in importer.profiles where importer.isSelected(profile) {
                        let installed = profile.browser.listsForBookmarks
                            && !profile.browser.isFoundOnDisk
                            && importImages.installedBrowserURL(profile.browser, appURL: apps[profile.browser] ?? nil) != nil
                        if !installed {
                            importer.toggle(profile)
                        }
                    }
                }
                if importer.canStart {
                    importer.start()
                }
            }
        case "importToggleProfile":
            if let id = params["id"]?.stringValue,
               let profile = state.model.importer.profiles.first(where: { $0.id == id }) {
                state.sound.play(.interact)
                state.model.importer.toggle(profile)
            }
        case "importToggleKind":
            if let raw = params["kind"]?.stringValue, let kind = ImportDataKind(rawValue: raw) {
                state.sound.play(.interact)
                state.model.importer.toggle(kind)
            }
        case "importToggleKeepInSync":
            state.sound.play(.interact)
            state.model.importer.toggleKeepInSync()
        case "importAskAccess":
            if let raw = params["browser"]?.stringValue,
               let browser = state.model.importer.awaitingAccess.first(where: { $0.rawValue == raw }) {
                state.sound.play(.interact)
                state.model.importer.askAccess(browser)
            }
        case "importOpenFullDiskAccess":
            state.sound.play(.interact)
            state.model.importer.openFullDiskAccessSettings()
        case "importSkipPasswords":
            state.sound.play(.interact)
            state.model.importer.skipPasswords()
        case "importBackFromExplainer":
            let importer = state.model.importer
            state.sound.play(.stepBack)
            if importer.explainingAccess != nil {
                importer.cancelAccess()
            } else if importer.isConfirmingPasswords {
                importer.backFromConsent()
            }
        case "importFromFiles":
            state.sound.play(.interact)
            state.model.importer.importFromFiles()
        case "importPasswordsCSV":
            state.sound.play(.interact)
            state.model.importer.importPasswordsFromCSV()
        case "importClassic": state.startClassicImport()
        case "setWorkStyle":
            if let raw = params["value"]?.stringValue, let style = WorkStyle(rawValue: raw) {
                state.model.makeItYours.setWorkStyle(style)
                state.host?.previewWorkStyle(style)
                state.sound.play(.interact)
            }
        case "setDensity":
            if let id = params["value"]?.stringValue {
                _ = state.model.makeItYours.setDensity(id)
                state.sound.play(.interact)
            }
        case "setTextSize":
            let points = params["points"]?.doubleValue
            _ = state.model.makeItYours.setTextSize(points)
            state.host?.setPersonalizeBackgroundComposerHidden(false)
            state.sound.play(.interact)
        case "setPersonalizePreviewOpen":
            let open = params["open"]?.boolValue == true
            state.host?.setPersonalizeBackgroundComposerHidden(!open)
        case "setBackground":
            let id = params["value"]?.stringValue
            _ = state.model.makeItYours.setBackground(id?.isEmpty == true ? nil : id)
            state.sound.play(.interact)
        case "resetMakeItYours":
            state.model.makeItYours.setWorkStyle(.gui)
            _ = state.model.makeItYours.setDensity(FirstRunChoices.defaultDensity)
            _ = state.model.makeItYours.setTextSize(nil)
            _ = state.model.makeItYours.setBackground(nil)
            state.host?.previewWorkStyle(.gui)
            state.sound.play(.stepBack)
        case "playCue":
            if let raw = params["cue"]?.stringValue, let cue = OnboardingSoundEngine.Cue(rawValue: raw) {
                state.sound.play(cue)
            }
        case "triggerShortcut":
            if let id = params["id"]?.stringValue {
                state.triggerTourShortcut(id)
            }
        case "finish":
            state.finish(completed: params["completed"]?.boolValue ?? false)
        default:
            throw PageError.invalidParams("unknown immersive action: \(action)")
        }
        return [:]
    }

    /// The card's Agents ops, which the shared list sends (`ops.ts` `OPS.signIn`, `OPS.install`,
    /// `OPS.accountsRun`): only on the Agents stage. Nil for any other op.
    private func agentsCall(_ op: String, _ params: JSONValue) async throws -> JSONValue? {
        let agents = state.model.agents
        switch op {
        case "cmux.onboarding.agents.signIn", "cmux.onboarding.agents.install":
            guard state.stage == .agents else { throw PageError.invalidParams("\(op) is the Agents stage's") }
            guard let id = params["id"]?.stringValue, !id.isEmpty else { throw PageError.invalidParams("id is required") }
            state.sound.play(.interact)
            if op.hasSuffix(".signIn") { agents.signIn(id) } else { agents.install(id) }
            return [:]
        case "cmux.onboarding.agents.openPage":
            // A missing agent's setup guide (the vendor's install page beside Install): only those pages, in
            // another app, so the stage steps aside for it first (the hand-off route's external link).
            guard let raw = params["url"]?.stringValue, let url = URL(string: raw),
                  OnboardingAgent.installPages.values.contains(url) else { throw PageError.invalidParams("not an agent's install page") }
            state.model.handoff.begin(.externalLink)
            state.model.services.openExternal(url)
            return [:]
        case OnboardingSignIn.op:
            guard state.stage == .agents, let signIn = agents.source?.onboardingSignIn else { throw PageError.unknownOp(op) }
            return try await signIn.forward(params)
        default:
            return nil
        }
    }

    func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        guard stream == "cmux.onboarding.changed" else { throw PageError.unknownOp(stream) }
        let task = Task { [weak self] in
            for await snap in ObservationStream({ [weak self] in self?.payload() }) {
                guard !Task.isCancelled else { return }
                guard let snap, let json = try? Self.json(snap) else { continue }
                onEvent(json)
            }
        }
        return PageSubscription { task.cancel() }
    }

    private func dataURI(for image: NSImage, cacheKey: String, side: CGFloat) -> String? {
        if let cached = encodedIcons[cacheKey] { return cached }
        let targetSize = NSSize(width: side, height: side)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(targetSize.width),
            pixelsHigh: Int(targetSize.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
        guard let rep else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: targetSize), from: .zero, operation: .sourceOver, fraction: 1)
        if image.isTemplate {
            NSColor.white.withAlphaComponent(0.92).setFill()
            NSRect(origin: .zero, size: targetSize).fill(using: .sourceAtop)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let uri = "data:image/png;base64," + png.base64EncodedString()
        encodedIcons[cacheKey] = uri
        return uri
    }

    private nonisolated static func json(_ value: ImmersivePagePayload) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(value))
    }
}

nonisolated struct ImmersivePagePayload: Encodable, Equatable {
    nonisolated struct SafeInsets: Encodable, Equatable, Sendable {
        var top: Double
        var bottom: Double
        var left: Double
        var right: Double
    }

    nonisolated struct RectBox: Encodable, Equatable, Sendable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double
    }

    nonisolated struct DensityItem: Encodable, Equatable, Sendable {
        var id: String
        var name: String
    }

    nonisolated struct BackdropItem: Encodable, Equatable, Sendable {
        var id: String?
        var name: String
        var preview: String?
    }

    nonisolated struct CueItem: Encodable, Equatable, Sendable { var id: String, label: String }

    var immersive: Bool
    var surface: String
    var stage: String
    var stageIndex: Int
    var isExpandingFromSplash: Bool
    var splashRealWindowReady: Bool
    var splashAudioReady: Bool
    var beat: Int
    var tourCounter: String
    var tourTitle: String
    var tourSubtitle: String
    var tourStatusHint: String?
    var tourInteractiveComplete: Bool
    var tourAutoAdvance: Bool
    var isCurrentBeatGated: Bool
    var nextRequiredShortcutID: String?
    var missingRequirementHint: String?
    var nudgeToken: Int
    var nudgeMessage: String?
    var isMuted: Bool
    var showDevBar: Bool
    var safeInsets: SafeInsets
    var showcaseRect: RectBox
    var splashWindowRect: RectBox
    var splashSidebarWidth: Double
    var splashSidebarMetrics: SplashSidebarMetrics?
    var splashTabBarHeight: Double
    var windowSurfaceColor: String
    var memberName: String
    var detectedAgentCount: Int
    var appIcon: String?
    var computerUseIcon: String?
    var splashReplayNonce: Int
    var agents: OnboardingPageState.Agents
    var signInAccounts: JSONValue
    var signInReadiness: JSONValue
    var launchAtLogin: Bool
    var accessibilityGranted: Bool
    var screenRecordingGranted: Bool
    var allPermissionsGranted: Bool
    var importer: OnboardingPageState.Importer?
    var importerCanStart: Bool
    var importerFlowProgress: Double?
    var classicImport: ImmersiveClassicImportPayload?
    var workStyle: String
    var density: String
    var densities: [DensityItem]
    var textSize: Double?
    var background: String?
    var backgrounds: [BackdropItem]
    var cues: [CueItem]
    var completedShortcuts: [String]
    var featureFlags: OnboardingFeatureFlags
    var handoffWait: OnboardingHandoffWait?
}
