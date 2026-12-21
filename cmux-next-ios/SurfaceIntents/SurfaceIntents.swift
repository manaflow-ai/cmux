import AppIntents
import CmuxMobileSurfaces
import Foundation

// The Live Activity's buttons: one App Intent per answer `SurfaceAction`. This file is
// compiled into the app and into the Live Activity widget extension, so `Button(intent:)`
// there names the same type the app performs. A `LiveActivityIntent` always runs in the
// app's process, where `SurfaceActions.performer` is set; another surface (CarPlay, Siri)
// reaches the same performer through `SurfaceActions.perform`.

/// Allow a permission an agent waits on, from the Lock Screen or the Dynamic Island.
struct AllowAskIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Allow"
    static let description = IntentDescription("Allows what an agent asked for.")
    static let isDiscoverable = false
    /// The phone must be unlocked, as for the notification's Allow (SECURITY.md "Glanceable surfaces").
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    /// In the background, unless the app must open to finish (`SurfaceActionResult.opened`).
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Event") var eventID: String
    @Parameter(title: "Always", default: false) var always: Bool

    init() {}
    init(eventID: String, always: Bool = false) {
        self.eventID = eventID
        self.always = always
    }

    func perform() async throws -> some IntentResult {
        try await finish(await SurfaceActions.perform(.allow(eventID: eventID, always: always)))
        return .result()
    }
}

/// Deny a permission.
struct DenyAskIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Deny"
    static let description = IntentDescription("Denies what an agent asked for.")
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Event") var eventID: String

    init() {}
    init(eventID: String) { self.eventID = eventID }

    func perform() async throws -> some IntentResult {
        try await finish(await SurfaceActions.perform(.deny(eventID: eventID)))
        return .result()
    }
}

/// Pick one option of a question.
struct AnswerAskIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer"
    static let description = IntentDescription("Answers an agent's question with one of its options.")
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Event") var eventID: String
    @Parameter(title: "Option") var option: Int

    init() {}
    init(eventID: String, option: Int) {
        self.eventID = eventID
        self.option = option
    }

    func perform() async throws -> some IntentResult {
        try await finish(await SurfaceActions.perform(.answer(eventID: eventID, option: option)))
        return .result()
    }
}

extension LiveActivityIntent {
    /// The app answered without opening, or set its screen to the ask (no trusted notification to
    /// answer from, Require Face ID on): then it comes forward where iOS lets an intent ask for it
    /// (iOS 26), else it shows the ask the next time it opens.
    func finish(_ result: SurfaceActionResult) async throws {
        guard result == .opened else { return }
        if #available(iOS 26.0, *) { try? await continueInForeground(nil, alwaysConfirm: false) }
    }
}
