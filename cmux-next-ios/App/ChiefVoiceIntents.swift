import AppIntents
import CmuxChiefVoiceCore
import CmuxMobileChief
import CmuxMobileModel
import CmuxMobileVoice

// App Intents for the iPhone Action Button, Siri, Spotlight, Shortcuts and the
// Shortcuts control in Control Center and on the Lock Screen
// (plans/cmux-next/ios-action-button-DESIGN.md). They live in the app target
// because App Intents metadata is extracted from the main bundle; each
// perform() is a one-line forward into ChiefVoice.

/// The app's one Chief call controller (the composition root names it once).
@MainActor
final class ChiefVoice {
    static let controller = ChiefVoiceController.live(sources: .shared)
}

/// Opens cmux into a live voice call with the user's Chief (Settings →
/// Chief Calls when no OpenAI API key is set). One button starts and stops:
/// pressing again with the call on screen hangs up; a minimized call comes back.
struct CallChiefIntent: AppIntent {
    static let title: LocalizedStringResource = "Call Chief"
    static let description = IntentDescription("Opens cmux and starts a live voice call with your Chief. Press again to hang up.")
    static let openAppWhenRun = true
    /// Calls are hidden for v1 (UnfinishedFeature.chiefCalls): Shortcuts and Spotlight do not list
    /// this action in Release, and the App Shortcut below is left out of Release.
    #if DEBUG
    static let isDiscoverable = true
    #else
    static let isDiscoverable = false
    #endif

    @MainActor
    func perform() async throws -> some IntentResult {
        // Hidden: a shortcut made before v1 only opens cmux (ChiefCallLauncher starts nothing).
        guard UnfinishedFeature.chiefCalls.isEnabled() else { return .result() }
        let call = ChiefLiveCall.shared
        if let session = call.session, !session.hasEnded, call.showsScreen {
            session.hangUp()
        } else {
            ChiefCallLauncher.shared.call()
        }
        return .result()
    }
}

/// Opens cmux and records a voice note for the user's Chief.
struct RecordChiefVoiceNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Record Voice Note for Chief"
    static let description = IntentDescription("Opens cmux and records a voice note. It is transcribed on this device and sent to your Chief.")
    static let openAppWhenRun = true
    /// Voice is hidden for v1 (UnfinishedFeature.voice): Shortcuts and Spotlight do not list this
    /// action in Release, and the App Shortcut below is left out of Release.
    #if DEBUG
    static let isDiscoverable = true
    #else
    static let isDiscoverable = false
    #endif

    @MainActor
    func perform() async throws -> some IntentResult {
        // Hidden: a shortcut made before v1 only opens cmux; nothing records.
        guard UnfinishedFeature.voice.isEnabled() else { return .result() }
        await ChiefVoice.controller.handle(.voiceNote)
        return .result()
    }
}

/// Turns voice control on, or off when it is on: it goes where you say and never talks back.
struct ControlWithVoiceIntent: AppIntent {
    static let title: LocalizedStringResource = "Control with Voice"
    static let description = IntentDescription("Opens cmux and listens for where to go: a workspace, a tab, a setting. It never speaks.")
    static let openAppWhenRun = true
    /// Hidden for v1 (UnfinishedFeature.voiceControl), as the voice actions above.
    #if DEBUG
    static let isDiscoverable = true
    #else
    static let isDiscoverable = false
    #endif

    @MainActor
    func perform() async throws -> some IntentResult {
        VoiceControlLauncher.shared.toggle()
        return .result()
    }
}

/// Message Chief from Shortcuts, Siri, Spotlight or the Action Button (the Mac's Message the
/// Chief from Any App): opens cmux with a message to the Chief, the text (if any) in it, ready
/// to send. Nothing is sent until the person taps Send.
struct MessageChiefIntent: AppIntent {
    static let title: LocalizedStringResource = "Message Chief"
    static let description = IntentDescription("Opens cmux with a message to your Chief, ready to send.")
    static let openAppWhenRun = true

    @Parameter(title: "Message", requestValueDialog: "What should Chief know?")
    var message: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Message Chief: \(\.$message)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        ChiefMessenger.shared.message(text: message)
        return .result()
    }
}

/// The App Shortcuts the Action Button setting and Siri list for cmux.
struct CmuxMobileAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        // Calls are hidden for v1 (UnfinishedFeature.chiefCalls): no Call Chief shortcut in Release.
        #if DEBUG
        AppShortcut(
            intent: CallChiefIntent(),
            phrases: [
                "Call my Chief in \(.applicationName)",
                "Call Chief in \(.applicationName)",
                "Talk to my Chief in \(.applicationName)",
            ],
            shortTitle: "Call Chief",
            systemImageName: "phone.fill"
        )
        // Voice is hidden for v1 (UnfinishedFeature.voice): no Voice Note shortcut in Release.
        AppShortcut(
            intent: RecordChiefVoiceNoteIntent(),
            phrases: [
                "Record a voice note for my Chief in \(.applicationName)",
                "Voice note for Chief in \(.applicationName)",
            ],
            shortTitle: "Voice Note for Chief",
            systemImageName: "waveform"
        )
        // Voice control is hidden for v1 (UnfinishedFeature.voiceControl).
        AppShortcut(
            intent: ControlWithVoiceIntent(),
            phrases: [
                "Control \(.applicationName) with my voice",
                "Voice control in \(.applicationName)",
            ],
            shortTitle: "Control with Voice",
            systemImageName: "mic.fill"
        )
        #endif
        AppShortcut(
            intent: MessageChiefIntent(),
            phrases: [
                "Message my Chief in \(.applicationName)",
                "Message Chief in \(.applicationName)",
            ],
            shortTitle: "Message Chief",
            systemImageName: "text.bubble"
        )
        AppShortcut(
            intent: NewAgentChatIntent(),
            phrases: [
                "New agent chat in \(.applicationName)",
                "Start an agent in \(.applicationName)",
            ],
            shortTitle: "New Agent Chat",
            systemImageName: "sparkle"
        )
    }
}
