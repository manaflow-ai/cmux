import AppKit
import CmuxNextDictation
import CmuxNextSettings

/// The composer's mic when `agentPane.dictationSource` is `.macos`: ends cmux's own dictation if
/// running and starts macOS Dictation (`startDictation:`) in the focused composer.
struct AgentPaneDictationHandoff {
    /// Ends cmux's own dictation wherever it runs (another pane's, Home's or a terminal's), keeping
    /// its words: the microphone goes to macOS Dictation, never to two listeners at once.
    var stopOwnDictation: () -> Void = {
        DictationMicrophone.shared.stopListening()
        DictationMicrophoneClaims.shared.yield()
    }
    /// macOS Dictation, in the composer that has the keyboard.
    var systemDictation: () -> Void = { _ = NSApp.tryToPerform(AgentPaneDictationKey.action, with: nil) }

    /// `dictation.sources`: retained as an empty list for wire compatibility with older pages.
    func sources() -> [[String: Any]] { [] }

    /// Why a hand-off did not happen.
    enum Failure: Error, Equatable {
        /// The source is cmux's own: the caller starts cmux's dictation.
        case ownDictation
        /// Automation ran it (`cmux action run`, an agent): only a person's own input starts
        /// system dictation.
        case notPersons
    }

    /// Sends the mic press to `setting`'s source: nil when macOS Dictation started, else why not.
    func handOff(_ setting: AgentPaneComposerSetting) -> Failure? {
        switch setting.dictationSource {
        case .cmux: return .ownDictation
        case .macos:
            stopOwnDictation()
            systemDictation()
            return nil
        }
    }

    /// The page's reply to `dictation.handoff`: success, or the failure's code.
    func reply(_ setting: AgentPaneComposerSetting) -> [String: Any] {
        guard let failure = handOff(setting) else { return AgentPaneReply.success() }
        let code = Self.code(failure)
        return AgentPaneReply.failure(code: code, message: code)
    }

    /// The code the page words a failure by (dictationSources.ts `handoffFailure`).
    static func code(_ failure: Failure) -> String {
        switch failure {
        case .ownDictation: "dictation.own"
        case .notPersons: "dictation.person_only"
        }
    }
}
