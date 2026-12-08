public import CmuxNextSettings
import Foundation

/// Drives an active or newly opened `ImmersiveOnboardingController` from `debug.onboarding`
/// control-socket commands without duplicating parsing or state mutation inside `CmuxNextApp`.
@MainActor
public struct ImmersiveOnboardingDebug {
    public init() {}
    public struct Command {
        public let close: Bool
        public let completed: Bool
        public let stageName: String?
        public let beatNumber: Int?
        public let devBar: Bool?
        public let mute: Bool?
        public let simGrant: Bool
        public let replay: Bool
        public let reset: Bool
        public let cueName: String?

        public init(
            close: Bool = false,
            completed: Bool = false,
            stageName: String? = nil,
            beatNumber: Int? = nil,
            devBar: Bool? = nil,
            mute: Bool? = nil,
            simGrant: Bool = false,
            replay: Bool = false,
            reset: Bool = false,
            cueName: String? = nil
        ) {
            self.close = close
            self.completed = completed
            self.stageName = stageName
            self.beatNumber = beatNumber
            self.devBar = devBar
            self.mute = mute
            self.simGrant = simGrant
            self.replay = replay
            self.reset = reset
            self.cueName = cueName
        }
    }

    public struct Status {
        public let isOpen: Bool
        public let stageLabel: String?
        public let stageIndex: Int?
        public let beatIndex: Int?
        public let isMuted: Bool?
        public let showDevBar: Bool?
        public let detectedAgentCount: Int?
        /// The Agents stage's rows as `id:installed`, `id:install` (an Install cmux offers) or `id:installing`, and
        /// whether its first read landed: a fresh copy's (`side-instance.sh make --fresh`) readback that Claude Code
        /// and Codex show as Install, which `agents` (installed only) cannot tell from a read that never landed.
        public var agentRows: [String] = []
        public var agentsLoaded = false
    }

    public static func run(
        _ command: Command,
        current: () -> ImmersiveOnboardingController?,
        show: (ImmersiveStage, TourBeat, Bool) -> Void,
        close: (Bool) -> Void
    ) -> Status {
        if command.close {
            close(command.completed)
            return Status(isOpen: false, stageLabel: nil, stageIndex: nil, beatIndex: nil, isMuted: nil, showDevBar: nil, detectedAgentCount: nil)
        }
        let stage = command.stageName.flatMap(ImmersiveStage.init(name:)) ?? .splash
        let beat = TourBeat(rawValue: max(1, min(4, command.beatNumber ?? 1))) ?? .chat
        let devBar = command.devBar ?? false
        if current()?.isPresented != true || command.stageName != nil || command.beatNumber != nil {
            show(stage, beat, devBar)
        }
        guard let ctrl = current() else {
            return Status(isOpen: false, stageLabel: nil, stageIndex: nil, beatIndex: nil, isMuted: nil, showDevBar: nil, detectedAgentCount: nil)
        }
        if let dev = command.devBar { ctrl.state.showDevBar = dev }
        if let mute = command.mute { ctrl.state.setMuted(mute) }
        if command.simGrant { ctrl.state.simulatePermissionGrant() }
        if command.replay { ctrl.state.replayCurrentBeat() }
        if command.reset { ctrl.state.resetDemoState() }
        if let cueName = command.cueName, let cue = OnboardingSoundEngine.Cue(rawValue: cueName) {
            ctrl.state.sound.play(cue)
        }
        return Status(
            isOpen: ctrl.isPresented,
            stageLabel: ctrl.state.stage.shortLabel,
            stageIndex: ctrl.state.stage.rawValue,
            beatIndex: ctrl.state.tourBeat.rawValue,
            isMuted: ctrl.state.isMuted,
            showDevBar: ctrl.state.showDevBar,
            detectedAgentCount: ctrl.state.detectedAgentCount,
            agentRows: agentRows(ctrl.state.model.agents),
            agentsLoaded: ctrl.state.model.agents.loaded
        )
    }

    static func agentRows(_ model: AgentsStepModel) -> [String] {
        model.agents.map { "\($0.id):installed" }
            + model.installable.map { "\($0.id):\(model.installs[$0.id] == .installing ? "installing" : "install")" }
    }

    public static func runJSON(
        _ params: [String: CmuxNextSettings.JSONValue],
        current: () -> ImmersiveOnboardingController?,
        show: (ImmersiveStage, TourBeat, Bool) -> Void,
        close: (Bool) -> Void
    ) -> CmuxNextSettings.JSONValue {
        let beatNumber: Int? = if case .number(let n) = params["beat"] { Int(n) } else { nil }
        let cmd = Command(
            close: params["close"]?.boolValue == true,
            completed: params["completed"]?.boolValue ?? false,
            stageName: params["stage"]?.stringValue,
            beatNumber: beatNumber,
            devBar: params["dev_bar"]?.boolValue,
            mute: params["mute"]?.boolValue,
            simGrant: params["sim_grant"]?.boolValue == true,
            replay: params["replay"]?.boolValue == true,
            reset: params["reset"]?.boolValue == true,
            cueName: params["cue"]?.stringValue
        )
        let status = run(cmd, current: current, show: show, close: close)
        // `handoff`: a reason (`accessibility`, `screenRecording`, `fullDiskAccess`, ...) begins that hand-off the way
        // a step does (System Settings' pane opens; no grant is asked), `end` comes back; every call answers its status.
        var handoff: CmuxNextSettings.JSONValue = .null
        if let ctrl = current(), let value = params["handoff"]?.stringValue {
            if value == "end" { ctrl.handoff.handoffReturn() }
            if let reason = OnboardingHandoffReason(rawValue: value) { ctrl.handoff.debugBegin(reason) }
            handoff = .object(ctrl.handoff.debugStatus.mapValues { .string($0) })
        } else if let ctrl = current(), params["handoff_status"]?.boolValue == true {
            handoff = .object(ctrl.handoff.debugStatus.mapValues { .string($0) })
        }
        // The Agents stage's rows as the page draws them (the card's list): id, name, installed, sign-in, and
        // whether the providers' in-place sign-in is on (a daemon with `_acpmux/account/readiness`).
        var agentRows: CmuxNextSettings.JSONValue = .null
        var inPlaceSignIn: CmuxNextSettings.JSONValue = .null
        if let ctrl = current() {
            let agents = ctrl.state.model.agents
            agentRows = .array((agents.agents + agents.installable).map { agent in
                .object(["id": .string(agent.id), "name": .string(agent.name), "installed": .bool(agent.installed),
                         "auth": .string(agent.auth.rawValue)])
            })
            inPlaceSignIn = .bool((agents.source?.onboardingSignIn?.state().readiness ?? .null) != .null)
        }
        guard let stage = status.stageLabel, let idx = status.stageIndex, let beat = status.beatIndex else {
            return .object(["immersive_open": .bool(false)])
        }
        return .object([
            "handoff": handoff,
            "immersive_open": .bool(status.isOpen),
            "stage": .string(stage),
            "stage_index": .number(Double(idx)),
            "beat": .number(Double(beat)),
            "muted": .bool(status.isMuted ?? false),
            "dev_bar": .bool(status.showDevBar ?? false),
            "agents": .number(Double(status.detectedAgentCount ?? 0)),
            "agents_loaded": .bool(status.agentsLoaded),
            "agent_rows": agentRows,
            "in_place_sign_in": inPlaceSignIn,
        ])
    }
}
