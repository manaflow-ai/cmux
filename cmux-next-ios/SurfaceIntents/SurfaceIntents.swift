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

    @Parameter(title: "Event") var eventID: String
    @Parameter(title: "Always", default: false) var always: Bool

    init() {}
    init(eventID: String, always: Bool = false) {
        self.eventID = eventID
        self.always = always
    }

    func perform() async throws -> some IntentResult {
        _ = await SurfaceActions.perform(.allow(eventID: eventID, always: always))
        return .result()
    }
}

/// Deny a permission.
struct DenyAskIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Deny"
    static let description = IntentDescription("Denies what an agent asked for.")
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Event") var eventID: String

    init() {}
    init(eventID: String) { self.eventID = eventID }

    func perform() async throws -> some IntentResult {
        _ = await SurfaceActions.perform(.deny(eventID: eventID))
        return .result()
    }
}

/// Pick one option of a question.
struct AnswerAskIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer"
    static let description = IntentDescription("Answers an agent's question with one of its options.")
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Event") var eventID: String
    @Parameter(title: "Option") var option: Int

    init() {}
    init(eventID: String, option: Int) {
        self.eventID = eventID
        self.option = option
    }

    func perform() async throws -> some IntentResult {
        _ = await SurfaceActions.perform(.answer(eventID: eventID, option: option))
        return .result()
    }
}
