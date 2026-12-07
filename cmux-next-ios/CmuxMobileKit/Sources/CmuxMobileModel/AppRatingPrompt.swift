import Foundation
import Observation

/// Policy parameters governing when cmux may ask the user to rate the app on the App Store
/// inline at the end of a completed agent GUI response.
///
/// Design goals:
/// - **Earned trust first**: never prompt on day 0 or on the first couple of responses.
/// - **Permanent suppression after rating**: once the user taps Rate, confirms "Already rated",
///   or rates from Settings → Help, never ask again.
/// - **Long cooldown after showing**: once shown on a response (even if ignored without tapping),
///   do not show again for 120 days (~4 months, matching StoreKit's 3-per-365-days OS quota),
///   and 180 days (~6 months) after any subsequent show, plus fresh response engagement.
public struct AppRatingPromptPolicy: Equatable, Sendable {
    /// Minimum time since the installation was first seen before the first inline ask.
    public var minInstallAge: TimeInterval
    /// Minimum completed, qualifying GUI responses before the first inline ask.
    public var minQualifyingResponses: Int
    /// Cooldown after the first time the inline prompt was shown (120 days ≈ 4 months).
    public var firstCooldown: TimeInterval
    /// Cooldown after the second or later time the inline prompt was shown (180 days ≈ 6 months).
    public var subsequentCooldown: TimeInterval
    /// Minimum new qualifying GUI responses required after a prior show before showing again.
    public var minResponsesBetweenPrompts: Int

    public static let standard = AppRatingPromptPolicy(
        minInstallAge: 3 * 86_400,
        minQualifyingResponses: 5,
        firstCooldown: 120 * 86_400,
        subsequentCooldown: 180 * 86_400,
        minResponsesBetweenPrompts: 10
    )

    public init(
        minInstallAge: TimeInterval = 3 * 86_400,
        minQualifyingResponses: Int = 5,
        firstCooldown: TimeInterval = 120 * 86_400,
        subsequentCooldown: TimeInterval = 180 * 86_400,
        minResponsesBetweenPrompts: Int = 10
    ) {
        self.minInstallAge = minInstallAge
        self.minQualifyingResponses = minQualifyingResponses
        self.firstCooldown = firstCooldown
        self.subsequentCooldown = subsequentCooldown
        self.minResponsesBetweenPrompts = minResponsesBetweenPrompts
    }

    /// Required waiting period after `shownCount` prior presentations.
    public func cooldown(afterShownCount shownCount: Int) -> TimeInterval {
        shownCount <= 1 ? firstCooldown : subsequentCooldown
    }

    /// Pure eligibility decision from current persisted state, clock, and runtime context.
    public func evaluate(
        state: AppRatingPromptState,
        now: Date,
        mode: AppRatingPromptMode = .auto,
        suppressed: Bool = false,
        hasActivePromptElsewhere: Bool = false
    ) -> AppRatingPromptEligibility {
        // Permanent terminal guard: once rated, never show again under any mode.
        if state.hasRated {
            return .ineligible(.alreadyRated)
        }
        if mode == .off {
            return .ineligible(.disabledBySwitch)
        }
        if hasActivePromptElsewhere {
            return .ineligible(.activePromptElsewhere)
        }
        if mode == .always {
            return .eligible
        }
        if suppressed {
            return .ineligible(.suppressedContext)
        }

        let firstSeen = state.firstSeenAt ?? now
        let installAge = max(0, now.timeIntervalSince(firstSeen))
        if installAge < minInstallAge {
            return .ineligible(.installTooNew(remaining: minInstallAge - installAge))
        }

        if state.shownCount == 0 {
            if state.qualifyingResponseCount < minQualifyingResponses {
                return .ineligible(.notEnoughResponses(
                    have: state.qualifyingResponseCount,
                    need: minQualifyingResponses
                ))
            }
            return .eligible
        }

        let requiredCooldown = cooldown(afterShownCount: state.shownCount)
        if let anchor = state.lastPromptActivityAt {
            let elapsed = now.timeIntervalSince(anchor)
            if elapsed < requiredCooldown {
                return .ineligible(.inCooldown(remaining: requiredCooldown - elapsed))
            }
        }
        if state.responsesSinceLastShow < minResponsesBetweenPrompts {
            return .ineligible(.notEnoughResponsesSinceShow(
                have: state.responsesSinceLastShow,
                need: minResponsesBetweenPrompts
            ))
        }
        return .eligible
    }
}

/// Runtime override mode controlled by `DevSwitch.ratingPrompt` in DEBUG builds.
/// Shipping (non-DEBUG) builds always evaluate as `.auto`.
public enum AppRatingPromptMode: String, Equatable, Sendable {
    /// Normal production policy (install age, response count, long cooldown, permanent rated stop).
    case auto
    /// DEBUG-only: bypass install age, response count, and cooldown on the next completed response
    /// (still stops permanently once rated).
    case always
    /// DEBUG-only: suppress the inline prompt completely.
    case off

    public static let switchName = "chat.ratingPrompt"
    public static var switchKey: String { DevSwitches.key(switchName) }

    #if DEBUG
    public static let readsDevSwitch = true
    #else
    public static let readsDevSwitch = false
    #endif

    public static func current(in defaults: UserDefaults = .standard) -> AppRatingPromptMode {
        resolve(stored: defaults.string(forKey: switchKey))
    }

    public static func resolve(stored: String?, readsDevSwitch: Bool = Self.readsDevSwitch) -> AppRatingPromptMode {
        guard readsDevSwitch else { return .auto }
        switch stored {
        case "always": return .always
        case "off": return .off
        default: return .auto
        }
    }
}

/// Result of evaluating whether the inline App Store rating prompt may appear.
public enum AppRatingPromptEligibility: Equatable, Sendable {
    case eligible
    case ineligible(Reason)

    public enum Reason: Equatable, Sendable {
        case alreadyRated
        case disabledBySwitch
        case suppressedContext
        case activePromptElsewhere
        case installTooNew(remaining: TimeInterval)
        case notEnoughResponses(have: Int, need: Int)
        case inCooldown(remaining: TimeInterval)
        case notEnoughResponsesSinceShow(have: Int, need: Int)
    }

    public var isEligible: Bool {
        if case .eligible = self { return true }
        return false
    }
}

/// Durable installation-level record for the inline App Store rating prompt.
public struct AppRatingPromptState: Codable, Equatable, Sendable {
    public enum RatedReason: String, Codable, Equatable, Sendable {
        /// User tapped "Rate on App Store" on the inline prompt (invoked StoreKit `requestReview`).
        case requestedReview
        /// User tapped "Already rated" on the inline prompt.
        case alreadyRated
        /// User tapped "Rate cmux" in Settings → Help.
        case settingsAction
    }

    public var version: Int = 1
    public var firstSeenAt: Date?
    public var qualifyingResponseCount: Int = 0
    public var responsesSinceLastShow: Int = 0
    public var shownCount: Int = 0
    public var lastShownAt: Date?
    public var lastDismissedAt: Date?
    public var ratedAt: Date?
    public var ratedReason: RatedReason?
    public var lastShownAppVersion: String?

    public init(
        version: Int = 1,
        firstSeenAt: Date? = nil,
        qualifyingResponseCount: Int = 0,
        responsesSinceLastShow: Int = 0,
        shownCount: Int = 0,
        lastShownAt: Date? = nil,
        lastDismissedAt: Date? = nil,
        ratedAt: Date? = nil,
        ratedReason: RatedReason? = nil,
        lastShownAppVersion: String? = nil
    ) {
        self.version = version
        self.firstSeenAt = firstSeenAt
        self.qualifyingResponseCount = qualifyingResponseCount
        self.responsesSinceLastShow = responsesSinceLastShow
        self.shownCount = shownCount
        self.lastShownAt = lastShownAt
        self.lastDismissedAt = lastDismissedAt
        self.ratedAt = ratedAt
        self.ratedReason = ratedReason
        self.lastShownAppVersion = lastShownAppVersion
    }

    /// True once the user has rated (or confirmed they already rated). Permanent and never resets.
    public var hasRated: Bool { ratedAt != nil }

    /// The latest timestamp representing user exposure or dismissal, anchoring the cooldown window.
    public var lastPromptActivityAt: Date? {
        switch (lastShownAt, lastDismissedAt) {
        case (let shown?, let dismissed?): max(shown, dismissed)
        case (let shown?, nil): shown
        case (nil, let dismissed?): dismissed
        case (nil, nil): nil
        }
    }
}

/// Single owner for the inline App Store rating prompt's persisted state and active attachment.
///
/// Persists atomically to a small JSON file in Application Support rather than `UserDefaults` so
/// recording responses never fires `UserDefaults.didChangeNotification` into SwiftUI `@AppStorage`
/// observers (avoiding the invalidation loop seen in cmux#74455).
@MainActor
@Observable
public final class AppRatingPromptStore {
    public struct ActivePrompt: Equatable, Sendable {
        public enum Phase: Equatable, Sendable {
            /// Prompting quietly at the end of the turn.
            case asking
            /// User tapped "Rate on App Store"; showing a calm inline thank-you confirmation.
            case thanked
        }

        public let sessionID: String
        public let turnID: String
        public var phase: Phase

        public init(sessionID: String, turnID: String, phase: Phase = .asking) {
            self.sessionID = sessionID
            self.turnID = turnID
            self.phase = phase
        }
    }

    public static let shared = AppRatingPromptStore()

    /// Public App Store Connect ID for plain `cmux` (`com.cmux.app`).
    public static let appStoreID = "6783338052"

    /// Canonical App Store Write Review URL (used from Settings → Help).
    public static let writeReviewURL = URL(string: "https://apps.apple.com/app/id\(appStoreID)?action=write-review")!

    public let url: URL?
    public var policy: AppRatingPromptPolicy
    public private(set) var state: AppRatingPromptState
    /// The single currently displayed inline prompt across the entire app, if any.
    public private(set) var activePrompt: ActivePrompt?

    @ObservationIgnored private let clock: @MainActor () -> Date
    @ObservationIgnored private let appVersion: @MainActor () -> String?
    @ObservationIgnored private let modeProvider: @MainActor () -> AppRatingPromptMode
    @ObservationIgnored private let suppressedProvider: @MainActor () -> Bool
    @ObservationIgnored private var recordedTurnKeys: Set<String> = []
    @ObservationIgnored private var recordedTurnOrder: [String] = []
    @ObservationIgnored private static let dedupeLimit = 256

    /// Shared suppression hook set by the app shell when running the App Review demo account or
    /// automated review walks so those sessions never get an unexpected rating prompt.
    @ObservationIgnored public var isSuppressed: Bool = false

    public init(
        url: URL? = AppRatingPromptStore.defaultURL,
        policy: AppRatingPromptPolicy = .standard,
        clock: @escaping @MainActor () -> Date = { Date() },
        appVersion: @escaping @MainActor () -> String? = {
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        },
        mode: @escaping @MainActor () -> AppRatingPromptMode = { AppRatingPromptMode.current() },
        suppressed: @escaping @MainActor () -> Bool = { false }
    ) {
        self.url = url
        self.policy = policy
        self.clock = clock
        self.appVersion = appVersion
        self.modeProvider = mode
        self.suppressedProvider = suppressed
        if let url, let data = try? Data(contentsOf: url),
           let decoded = try? Self.decoder.decode(AppRatingPromptState.self, from: data) {
            self.state = decoded
        } else {
            self.state = AppRatingPromptState()
        }
    }

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appending(path: "AppRating", directoryHint: .isDirectory).appending(path: "state.json")
    }

    /// Stamps `firstSeenAt` once on first launch/use so the install-age clock starts cleanly.
    public func noteAppSeen() {
        guard state.firstSeenAt == nil else { return }
        state.firstSeenAt = clock()
        persist()
    }

    /// Evaluates current eligibility without mutating state (useful for diagnostics and tests).
    public func currentEligibility(forSession sessionID: String, turnID: String) -> AppRatingPromptEligibility {
        let activeElsewhere: Bool = if let active = activePrompt {
            !(active.sessionID == sessionID && active.turnID == turnID)
        } else {
            false
        }
        return policy.evaluate(
            state: state,
            now: clock(),
            mode: modeProvider(),
            suppressed: isSuppressed || suppressedProvider(),
            hasActivePromptElsewhere: activeElsewhere
        )
    }

    /// Records a live, completed, substantive GUI response for `(sessionID, turnID)`.
    ///
    /// - Parameters:
    ///   - sessionID: The agent chat session identifier.
    ///   - turnID: The completed turn identifier.
    ///   - canShowInline: `true` when the turn is visually calm (no open permission/question,
    ///     no NextStep/wrap-up card, no queued follow-up prompts, chat is active).
    /// - Returns: `true` if the inline rating prompt was attached to this turn.
    @discardableResult
    public func recordQualifyingResponse(
        sessionID: String,
        turnID: String,
        canShowInline: Bool = true
    ) -> Bool {
        let key = "\(sessionID)::\(turnID)"
        guard !recordedTurnKeys.contains(key) else {
            return activePrompt?.sessionID == sessionID && activePrompt?.turnID == turnID
        }
        rememberTurnKey(key)

        let now = clock()
        if state.firstSeenAt == nil {
            state.firstSeenAt = now
        }
        state.qualifyingResponseCount += 1
        if state.shownCount > 0 {
            state.responsesSinceLastShow += 1
        }

        guard canShowInline else {
            persist()
            return false
        }

        let decision = currentEligibility(forSession: sessionID, turnID: turnID)
        guard decision.isEligible else {
            persist()
            return false
        }

        // Record presentation immediately: even if the user ignores the inline prompt and never
        // taps anything, it counts as shown and enters the long cooldown right away.
        state.shownCount += 1
        state.lastShownAt = now
        state.responsesSinceLastShow = 0
        state.lastShownAppVersion = appVersion()
        activePrompt = ActivePrompt(sessionID: sessionID, turnID: turnID, phase: .asking)
        persist()
        return true
    }

    /// Returns the active inline prompt if it belongs to `sessionID`.
    public func activePrompt(forSession sessionID: String) -> ActivePrompt? {
        guard let prompt = activePrompt, prompt.sessionID == sessionID else { return nil }
        return prompt
    }

    /// User tapped "Rate on App Store". Permanently marks rated and morphs the inline card into
    /// a calm thank-you state while StoreKit presents the system rating sheet.
    public func userRequestedReview(sessionID: String, turnID: String) {
        let now = clock()
        state.ratedAt = now
        state.ratedReason = .requestedReview
        if var active = activePrompt, active.sessionID == sessionID, active.turnID == turnID {
            active.phase = .thanked
            activePrompt = active
        }
        persist()
    }

    /// User tapped "Already rated". Permanently marks rated and dismisses the inline card.
    public func userConfirmedAlreadyRated(sessionID: String, turnID: String) {
        let now = clock()
        state.ratedAt = now
        state.ratedReason = .alreadyRated
        if activePrompt?.sessionID == sessionID, activePrompt?.turnID == turnID {
            activePrompt = nil
        }
        persist()
    }

    /// User tapped "Not now" or the quiet close button. Reinforces cooldown and dismisses the card.
    public func userDismissed(sessionID: String, turnID: String) {
        let now = clock()
        state.lastDismissedAt = now
        if activePrompt?.sessionID == sessionID, activePrompt?.turnID == turnID {
            activePrompt = nil
        }
        persist()
    }

    /// User rated from Settings → Help. Permanently suppresses future inline prompts.
    public func markRatedFromSettings() {
        state.ratedAt = clock()
        state.ratedReason = .settingsAction
        activePrompt = nil
        persist()
    }

    /// When the user sends a new prompt in `sessionID`, clear the previous turn's inline prompt
    /// so it never lingers as clutter in chat history.
    public func clearActivePromptIfSuperseded(sessionID: String, latestTurnID: String) {
        guard let active = activePrompt, active.sessionID == sessionID, active.turnID != latestTurnID else { return }
        activePrompt = nil
    }

    /// Dismisses a `.thanked` confirmation row once the user taps dismiss or leaves the screen.
    public func clearThankedPrompt(sessionID: String, turnID: String) {
        guard let active = activePrompt,
              active.sessionID == sessionID,
              active.turnID == turnID,
              active.phase == .thanked else { return }
        activePrompt = nil
    }

    #if DEBUG
    /// Attaches a prompt directly for DEBUG gallery captures and UI tests without touching disk.
    public func setPreviewPrompt(sessionID: String, turnID: String, phase: ActivePrompt.Phase = .asking) {
        activePrompt = ActivePrompt(sessionID: sessionID, turnID: turnID, phase: phase)
    }

    /// Resets persisted and in-memory state for DEBUG QA and UI testing.
    public func resetForDebug() {
        state = AppRatingPromptState()
        activePrompt = nil
        recordedTurnKeys.removeAll()
        recordedTurnOrder.removeAll()
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }
    #endif

    // MARK: - Helpers

    private func rememberTurnKey(_ key: String) {
        recordedTurnKeys.insert(key)
        recordedTurnOrder.append(key)
        if recordedTurnOrder.count > Self.dedupeLimit {
            let oldest = recordedTurnOrder.removeFirst()
            recordedTurnKeys.remove(oldest)
        }
    }

    private func persist() {
        guard let url, let data = try? Self.encoder.encode(state) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
