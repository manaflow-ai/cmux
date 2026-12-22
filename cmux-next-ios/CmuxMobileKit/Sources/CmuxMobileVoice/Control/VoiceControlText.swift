import Foundation

/// The voice bar's words (Resources/Localizable.xcstrings).
// lint:allow namespace: the module's string table; each member is a catalog lookup with no owning type.
public enum VoiceControlText {
    static var preparing: String { String(localized: "voiceControl.preparing", defaultValue: "Getting ready…", bundle: .module) }
    static func downloading(_ percent: Int) -> String {
        String(format: String(localized: "voiceControl.downloading", defaultValue: "Downloading speech model, %lld%%", bundle: .module), percent)
    }
    static var listening: String { String(localized: "voiceControl.listening", defaultValue: "Say where to go", bundle: .module) }
    static var paused: String { String(localized: "voiceControl.paused", defaultValue: "Paused", bundle: .module) }
    static var cancelled: String { String(localized: "voiceControl.cancelled", defaultValue: "Cancelled", bundle: .module) }
    static var help: String { String(localized: "voiceControl.help", defaultValue: "Things to say", bundle: .module) }
    static var choose: String { String(localized: "voiceControl.choose", defaultValue: "Which one?", bundle: .module) }
    static func refused(_ word: String) -> String {
        String(format: String(localized: "voiceControl.refused", defaultValue: "Voice can’t do that (“%@”)", bundle: .module), word)
    }
    static var refusedDetail: String {
        String(localized: "voiceControl.refused.detail", defaultValue: "It only opens, shows and scrolls. Nothing was changed.", bundle: .module)
    }
    static var unsure: String { String(localized: "voiceControl.unsure", defaultValue: "Didn’t catch that", bundle: .module) }
    static var end: String { String(localized: "voiceControl.end", defaultValue: "End Voice", bundle: .module) }
    public static var start: String { String(localized: "voiceControl.start", defaultValue: "Control with Voice", bundle: .module) }
    static var tryAgain: String { String(localized: "voiceControl.tryAgain", defaultValue: "Try Again", bundle: .module) }
    static var openSettings: String { String(localized: "voiceControl.openSettings", defaultValue: "Settings", bundle: .module) }

    static func failure(_ failure: VoiceFailure) -> (title: String, detail: String) {
        switch failure {
        case .microphoneDenied:
            (String(localized: "voiceControl.failure.microphone", defaultValue: "Microphone is off", bundle: .module),
             String(localized: "voiceControl.failure.microphone.detail", defaultValue: "Allow it for cmux in Settings.", bundle: .module))
        case .modelNeedsNetwork:
            (String(localized: "voiceControl.failure.network", defaultValue: "You’re offline", bundle: .module),
             String(localized: "voiceControl.failure.network.detail", defaultValue: "The speech model downloads once. After that voice works offline.", bundle: .module))
        case .modelFailed:
            (String(localized: "voiceControl.failure.model", defaultValue: "Speech didn’t load", bundle: .module),
             String(localized: "voiceControl.failure.model.detail", defaultValue: "Nothing was recorded.", bundle: .module))
        case .microphoneFailed:
            (String(localized: "voiceControl.failure.start", defaultValue: "Microphone didn’t start", bundle: .module),
             String(localized: "voiceControl.failure.start.detail", defaultValue: "Another app may be using it.", bundle: .module))
        }
    }

    /// One thing to say, in the help list.
    struct Example: Identifiable {
        let words: String
        var id: String { words }
    }

    /// The help list: one example per kind of thing, all of them commands (`VoiceAllowlistTests`).
    static var examples: [Example] {
        ["Open web dashboard", "Next tab", "New terminal", "Show all tabs", "Go to notifications settings", "Scroll to the bottom",
         "Show the working agent", "Go back", "Stop listening"].map(Example.init)
    }
}
