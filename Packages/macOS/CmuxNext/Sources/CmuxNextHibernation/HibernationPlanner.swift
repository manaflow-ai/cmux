internal import CCmuxLayoutReducerFFI
package import CmuxNextCompat
package import CmuxNextSettings
import Foundation

/// Which hidden pages hibernate now, and when to look again
/// (plans/cmux-next/tab-lifecycle.md). Pure: the App feeds it facts and a
/// clock reading; `BrowserHibernation` performs the result. Nonisolated: the encode and FFI call
/// never need the main actor. The rules are Rust's, the one copy
/// (`cmux-tab-discard`, ops `tab_discard_*` over the app FFI): this side adds only the agent-opened split.
nonisolated package struct HibernationPlanner {
    package init() {}
    /// One hidden page that could hibernate.
    nonisolated package struct Candidate: Hashable, Encodable {
        package var key: String
        /// Seconds since the page was last visible.
        package var hiddenFor: Double
        package var host: String?
        package var isPinned = false
        package var hasDevTools = false
        /// Camera or microphone in use (Page Info); the probe finds the rest (`PageProbe.capturing`).
        package var isCapturing = false
        /// The engine can save and restore its history.
        package var canRestore = true
        package var showsFormSubmission = false  // the shown document came from a POST (BR-R1)
        /// Times the person showed the tab in the last hour (`BrowserHibernation.focusWindow`).
        package var recentFocusCount = 0
        /// The page's memory (its renderers' footprint, shared ones split), when sampled.
        package var memoryBytes: UInt64?
        /// A download the page started still runs.
        package var isDownloading = false
        /// An agent holds the page's browser lease (its cursor is on it).
        package var hasAgentLease = false
        /// The probe kept the page lately (it played or held form input): under pressure it
        /// ranks after the others, so it does not hold up the relief of the rest.
        package var recentlyKept = false
        /// The page's site may show notifications (its permission is Allow): the timeout keeps it,
        /// memory pressure does not (Chrome's kNotificationsEnabled, proactive discards only).
        package var allowsNotifications = false
        /// An agent opened the page (`TabAgentMarks.opened`). With no `browser.hibernation` written it is
        /// still discarded once hidden and idle `agentPageMinutes`, while the person's own pages only freeze
        /// (Leo, 2026-12-07: "i still see these running tho they may be usefl but").
        package var agentOpened = false

        package init(key: String, hiddenFor: Double, host: String? = nil, isPinned: Bool = false, hasDevTools: Bool = false,
                     isCapturing: Bool = false, canRestore: Bool = true, showsFormSubmission: Bool = false,
                     recentFocusCount: Int = 0, memoryBytes: UInt64? = nil, isDownloading: Bool = false,
                     hasAgentLease: Bool = false, recentlyKept: Bool = false, allowsNotifications: Bool = false, agentOpened: Bool = false) {
            self.key = key
            self.hiddenFor = hiddenFor
            self.host = host
            self.isPinned = isPinned
            self.hasDevTools = hasDevTools
            self.isCapturing = isCapturing
            self.canRestore = canRestore
            self.showsFormSubmission = showsFormSubmission
            self.recentFocusCount = recentFocusCount
            self.memoryBytes = memoryBytes
            self.isDownloading = isDownloading
            self.hasAgentLease = hasAgentLease
            self.recentlyKept = recentlyKept
            self.allowsNotifications = allowsNotifications
            self.agentOpened = agentOpened
        }
    }

    /// How many pages one pass hibernates and how soon the next pass runs while more are due,
    /// so pages never all close at once (a page that wakes meanwhile drops out of the queue).
    nonisolated package struct Pace: Equatable {
        package var perPass: Int
        package var interval: Double
        /// Pages hidden less than this never go (the person just left them). Without pressure
        /// the timeout alone decides.
        package var minimumHidden: Double

        package static let normal = Pace(perPass: 2, interval: 5, minimumHidden: 0)
        package static let warning = Pace(perPass: 1, interval: 15, minimumHidden: 60)
        package static let critical = Pace(perPass: 3, interval: 3, minimumHidden: 10)

        package static func at(_ pressure: MemoryPressureLevel) -> Pace {
            switch pressure {
            case .normal: .normal
            case .warning: .warning
            case .critical: .critical
            }
        }
    }

    /// Why a page does not hibernate (reported by `debug.surfaces`).
    nonisolated package enum Exemption: String, Hashable {
        case disabled, excluded, pinned, devTools = "devtools", capturing, unsupported
        /// Found by the probe right before hibernating.
        case audio, formInput = "form_input"
        /// A running Web Audio context, at every memory pressure.
        case webAudio = "web_audio"
        /// The page would ask before it unloads (a `beforeunload` that cancels, after the person
        /// used the page or a child frame with a handler that the person used).
        case beforeUnload = "before_unload"
        /// A connected WebRTC peer connection.
        case webRTC = "web_rtc"
        /// An open USB, HID or serial device, or a connected Bluetooth GATT server.
        case connectedDevice = "connected_device"
        /// The person moved into a child frame whose fields cannot be read (Chromium's cross-origin frames).
        case unreadableFrame = "unreadable_frame"
        /// The page's site may show notifications; kept from the timeout, not from memory pressure.
        case notifications
        /// An agent chat whose agent works or waits on the person (AgentPageHibernation).
        case agentBusy = "agent_busy"
        /// The acpmux turn watch is down, so no chat's turn is known: every chat counts as busy.
        case agentTurnsUnknown = "agent_turns_unknown"
        case formSubmission = "form_submission"  // the page shows a form result (BR-R1)
        /// An agent called the page within `BrowserHibernation.agentGrace` (`cmux browser`, MCP, the REPL).
        case agentDriving = "agent_driving"
        /// Beside a pane's shown tab, or hovered (`browser.keepNeighborTabsAwake`).
        case neighbor
        /// The chat face of a session whose terminal face its pane draws now (Toggle Terminal and Chat): the
        /// swap back shows it at once and never rebuilds it (Leo, 2026-11-12: two live views of one session,
        /// instant both ways). At most one page per pane that shows such a terminal.
        case pairedFace = "paired_face"
        /// The page did not answer the probe: kept for `PageProbeHistory.unansweredLimit`
        /// probes in a row, then until memory pressure (its form edits are unknown). A page whose
        /// last answer kept it stays for as long as it does not answer.
        case unanswered
        /// A download the page started still runs.
        case downloading
        /// An agent holds the page's browser lease.
        case agentLease = "agent_lease"
        /// cmux.json does not set `browser.hibernation`: hidden pages only freeze, so they keep their
        /// state, and are never discarded on their own (`BrowserHibernationSetting.discardsAutomatically`).
        case keepsState = "keeps_state"
    }

    nonisolated package struct Plan: Equatable {
        /// Keys to hibernate now (after the probe).
        package var due: [String] = []
        /// Seconds until the next page reaches its deadline; nil when none will.
        package var nextCheck: Double?
        package var exemptions: [String: Exemption] = [:]
    }

    /// Seconds hidden before a page hibernates; nil means never (Rust `tab_discard_threshold`).
    package static func threshold(_ setting: BrowserHibernationSetting, pressure: MemoryPressureLevel) -> Double? {
        rust("tab_discard_threshold", Request(setting, pressure: pressure), as: Seconds.self)?.seconds
    }

    /// Why `candidate` never hibernates by the timeout or pressure (Rust `tab_discard_exemption`).
    package static func exemption(_ candidate: Candidate, setting: BrowserHibernationSetting) -> Exemption? {
        rust("tab_discard_exemption", Request(setting, candidate: candidate), as: Kept.self)?.exemption.flatMap(Exemption.init(rawValue:))
    }

    /// Which hidden pages freeze now, and when the next one will: after `freezeSeconds` hidden, whatever
    /// the hibernation mode, except pinned tabs (unless they hibernate too), excluded hosts, open DevTools,
    /// capture and an agent's lease (Rust `tab_discard_freeze_plan`).
    package static func freezePlan(_ setting: BrowserHibernationSetting, candidates: [Candidate]) -> Plan {
        rust("tab_discard_freeze_plan", Request(setting, candidates: candidates), as: Reply.self)?.plan ?? Plan()
    }

    /// Whether a hidden page may be discarded automatically. An agent-opened page is the exception
    /// to the person's default freeze-only policy. The caller separately checks whether hibernation is enabled.
    package static func discardsOnItsOwn(_ setting: BrowserHibernationSetting, agentOpened: Bool) -> Bool {
        setting.discardsAutomatically || agentOpened
    }

    /// Minutes a page an agent opened stays loaded while hidden and idle when `browser.hibernation` is not
    /// written (an agent's call or lease restarts its clock; the person's shows count as focus credit).
    package static let agentPageMinutes: Double = 10

    /// The setting a page an agent opened is planned with when the person's pages are not discarded: the
    /// same exclusions, pinned rule and pace, discarding after `agentPageMinutes` (or a shorter timeout).
    package static func agentPageSetting(_ setting: BrowserHibernationSetting) -> BrowserHibernationSetting {
        var agents = setting
        agents.discardsAutomatically = true
        agents.mode = .minutes(min(setting.hiddenMinutes ?? agentPageMinutes, agentPageMinutes))
        return agents
    }

    /// The pages to hibernate now, least valuable first, and when to look again (Rust `tab_discard_plan`).
    ///
    /// A page is due once its idleness reaches the timeout (`browser.hibernation`; 10 minutes at
    /// most under pressure). Under memory pressure, when no page is due, the least valuable page
    /// hidden at least `Pace.minimumHidden` goes anyway, to relieve it. Each pass takes at most
    /// `Pace.perPass` pages and looks again after `Pace.interval` while more are waiting.
    ///
    /// Without `discardsAutomatically` none of the person's pages is due, at any memory pressure: a
    /// discarded page reloads when it wakes, which the person did not ask for. A page an agent opened
    /// (`Candidate.agentOpened`) still goes after `agentPageMinutes` (`agentPageSetting`), on the same
    /// ranking, pace and exemptions: it stays in the strip and restores when shown.
    package static func plan(_ setting: BrowserHibernationSetting, pressure: MemoryPressureLevel, candidates: [Candidate]) -> Plan {
        guard setting.isEnabled, !setting.discardsAutomatically, candidates.contains(where: \.agentOpened) else {
            return rustPlan(setting, pressure: pressure, candidates: candidates)
        }
        var plan = rustPlan(agentPageSetting(setting), pressure: pressure, candidates: candidates.filter(\.agentOpened))
        plan.exemptions.merge(rustPlan(setting, pressure: pressure, candidates: candidates.filter { !$0.agentOpened }).exemptions) { $1 }
        return plan
    }

    private static func rustPlan(_ setting: BrowserHibernationSetting, pressure: MemoryPressureLevel, candidates: [Candidate]) -> Plan {
        rust("tab_discard_plan", Request(setting, pressure: pressure, candidates: candidates), as: Reply.self)?.plan ?? Plan()
    }

    /// A `tab_discard_*` request: the setting in Rust's snake_case shape, and what the op reads of the rest.
    nonisolated private struct Request: Encodable {
        var setting: BrowserHibernationSetting
        var pressure: MemoryPressureLevel = .normal
        var candidates: [Candidate]?
        var candidate: Candidate?

        init(_ setting: BrowserHibernationSetting, pressure: MemoryPressureLevel = .normal, candidates: [Candidate]? = nil,
             candidate: Candidate? = nil) {
            self.setting = setting
            self.pressure = pressure
            self.candidates = candidates
            self.candidate = candidate
        }

        private enum Keys: String, CodingKey {
            case setting, pressure, candidates, candidate, mode, exclusions
            case includesPinnedTabs = "includes_pinned_tabs", freezeSeconds = "freeze_seconds"
            case discardsAutomatically = "discards_automatically"
        }

        func encode(to encoder: any Encoder) throws {
            var root = encoder.container(keyedBy: Keys.self)
            var wire = root.nestedContainer(keyedBy: Keys.self, forKey: .setting)
            switch setting.mode {
            case .off: try wire.encode("off", forKey: .mode)
            case .moderate: try wire.encode("moderate", forKey: .mode)
            case .aggressive: try wire.encode("aggressive", forKey: .mode)
            case .minutes(let minutes): try wire.encode(minutes, forKey: .mode)
            }
            try wire.encode(setting.exclusions, forKey: .exclusions)
            try wire.encode(setting.includesPinnedTabs, forKey: .includesPinnedTabs)
            try wire.encode(setting.freezeSeconds, forKey: .freezeSeconds)  // null: never freeze
            try wire.encode(setting.discardsAutomatically, forKey: .discardsAutomatically)
            let level = switch pressure {
            case .normal: "normal"
            case .warning: "warning"
            case .critical: "critical"
            }
            try root.encode(level, forKey: .pressure)
            try root.encodeIfPresent(candidates, forKey: .candidates)
            try root.encodeIfPresent(candidate, forKey: .candidate)
        }
    }

    nonisolated private struct Reply: Decodable {
        var due: [String]
        var nextCheck: Double?
        var exemptions: [String: String]
        private enum CodingKeys: String, CodingKey { case due, nextCheck = "next_check", exemptions }
        var plan: Plan { Plan(due: due, nextCheck: nextCheck, exemptions: exemptions.compactMapValues(Exemption.init(rawValue:))) }
    }

    nonisolated private struct Seconds: Decodable { var seconds: Double? }
    nonisolated private struct Kept: Decodable { var exemption: String? }

    /// One `cmux_layout_reducer_json` call; nil when it fails (nothing hibernates, nothing freezes).
    private static func rust<T: Decodable>(_ operation: String, _ request: Request, as type: T.Type) -> T? {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase  // Candidate's fields; Request names its own keys
        guard let data = try? encoder.encode(request) else { return nil }
        var capacity = 4096 + (request.candidates?.count ?? 0) * 128
        for _ in 0..<2 {
            var output = [UInt8](repeating: 0, count: capacity)
            var length = 0
            let code: Int32 = data.withUnsafeBytes { bytes in
                operation.withCString { op in
                    output.withUnsafeMutableBytes { buffer in
                        cmux_layout_reducer_json(bytes.bindMemory(to: UInt8.self).baseAddress, data.count, op,
                                                 buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, &length)
                    }
                }
            }
            if code == CMUX_LAYOUT_REDUCER_ERR_BUFFER, length > capacity { capacity = length; continue }
            guard code == CMUX_LAYOUT_REDUCER_OK, length <= capacity else { return nil }
            return try? JSONDecoder().decode(type, from: Data(output.prefix(length)))
        }
        return nil
    }
}
