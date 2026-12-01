import AppKit
import CmuxNextDictation
import Foundation

// User-facing text of the agent pane host. The page's own text is in the
// TypeScript pane.

extension AgentPaneModel {
    /// Tab strip title of an agent tab before the page reports a session title.
    public static var tabTitle: String {
        String(localized: "agentPane.tab.title", defaultValue: "Agent", bundle: .localizedModule)
    }

    /// The page's file.open was refused or failed.
    static var openFileFailedMessage: String {
        String(localized: "agentPane.error.openFile", defaultValue: "The file could not be opened.", bundle: .localizedModule)
    }

    /// The page's browser.open (a turn's local web page) was refused or failed.
    static var openPreviewFailedMessage: String {
        String(localized: "agentPane.error.openPreview", defaultValue: "The page could not be opened.", bundle: .localizedModule)
    }

    /// The system screen capture could not start, or ended with an error and wrote no image.
    static var captureFailedMessage: String {
        String(localized: "agentPane.error.capture", defaultValue: "The screen capture failed.", bundle: .localizedModule)
    }

    /// A folder the person picked for a chat that no longer exists (a reboot wiped a temporary
    /// folder, a worktree was removed): which one, and the way out.
    static func folderMissingMessage(_ path: String) -> String {
        String(format: String(localized: "agentPane.error.folderMissing",
                              defaultValue: "The folder %@ no longer exists. Pick another folder.", bundle: .localizedModule),
               path)
    }

    /// The host's acpmux socket refused a page frame or could not connect (AgentPaneTransport).
    static var transportFailedMessage: String {
        String(localized: "agentPane.error.transport", defaultValue: "The app refused the agent connection.", bundle: .localizedModule)
    }

    /// A git read of the changes view failed or has no session host.
    static var gitFailedMessage: String {
        String(localized: "agentPane.error.git", defaultValue: "The changes could not be read.", bundle: .localizedModule)
    }

    /// A commit or push of the changes view failed or has no session host.
    static var gitWriteFailedMessage: String {
        String(localized: "agentPane.error.gitWrite", defaultValue: "The git command could not be completed.", bundle: .localizedModule)
    }

    /// Shell mode's `shell.run` came without a key press or click in the pane.
    static var shellGestureMessage: String {
        String(localized: "agentPane.shell.gestureRequired", defaultValue: "Not run", bundle: .localizedModule)
    }

    /// Why shell mode's command did not run, or was lost.
    /// `shell.complete` ran past its deadline (`shell.timed_out`).
    static var shellCompletionTimedOutMessage: String {
        String(localized: "agentPane.shell.completionTimedOut", defaultValue: "Completion timed out", bundle: .localizedModule)
    }

    static func shellFailureMessage(_ error: any Error) -> String {
        switch error as? AgentPaneShell.Failure {
        case .tooMany:
            String(localized: "agentPane.shell.tooMany", defaultValue: "Too many commands running", bundle: .localizedModule)
        case .folderMissing:
            String(localized: "agentPane.shell.folderMissing", defaultValue: "Folder not found", bundle: .localizedModule)
        case .unknownRun:
            String(localized: "agentPane.shell.unknownRun", defaultValue: "Output unavailable", bundle: .localizedModule)
        case .spawnFailed, nil:
            String(localized: "agentPane.shell.spawnFailed", defaultValue: "Could not start", bundle: .localizedModule)
        }
    }
}

extension AgentPaneView {
    /// The sheet that confirms a mode in which the agent acts without asking first.
    static var confirmModeTitle: String {
        String(localized: "agentPane.confirmMode.title", defaultValue: "Let the agent act without asking?", bundle: .localizedModule)
    }

    /// The sheet for a config option that is not a mode. `%1$@` is the option's display name and `%2$@` its display value.
    static var confirmOptionMessage: String {
        String(localized: "agentPane.confirmOption.message",
               defaultValue: "Change %1$@ to %2$@? Paired devices could then run actions without asking.", bundle: .localizedModule)
    }

    /// The display name for the non-mode setting that controls paired-device actions.
    static var confirmFastModeName: String {
        String(localized: "agentPane.confirmOption.fastMode", defaultValue: "Fast mode", bundle: .localizedModule)
    }

    static var confirmOptionOn: String {
        String(localized: "agentPane.confirmOption.on", defaultValue: "On", bundle: .localizedModule)
    }

    static var confirmOptionOff: String {
        String(localized: "agentPane.confirmOption.off", defaultValue: "Off", bundle: .localizedModule)
    }

    static var confirmModeButton: String {
        String(localized: "agentPane.confirmMode.switch", defaultValue: "Switch Mode", bundle: .localizedModule)
    }

    /// Shown while the pane's page keeps crashing; it still loads again by itself (``AgentPageCrashRetry``).
    static var crashedMessage: String {
        String(localized: "agentPane.crashed.message", defaultValue: "The agent pane keeps crashing. cmux will load it again shortly.",
               bundle: .localizedModule)
    }

    /// Shown when automation would open the inspector without an explicit focus request.
    static var inspectorNeedsFocus: String {
        String(localized: "agentPane.inspector.needsFocus", defaultValue: "Opening the ACP inspector requires focus.", bundle: .localizedModule)
    }

    /// Shown when automation would open Session Info without an explicit focus request.
    static var sessionInfoNeedsFocus: String {
        String(localized: "agentPane.sessionInfo.needsFocus", defaultValue: "Opening Session Info requires focus.", bundle: .localizedModule)
    }

    /// Why a page command's palette row (``AgentPageCommand``, its title) is greyed out: the focused
    /// chat does not offer it now.
    static func pageCommandUnavailable(_ title: String) -> String {
        String(format: String(localized: "agentPane.pageCommand.unavailable", defaultValue: "%@ isn't available in this chat.",
                              bundle: .localizedModule), title)
    }

    /// A greyed palette row's subtitle for a page command the focused chat does not offer now: the
    /// row already shows its title, so the subtitle does not repeat it.
    static var pageCommandUnavailableHere: String {
        String(localized: "agentPane.pageCommand.unavailableHere", defaultValue: "Not available in this chat.", bundle: .localizedModule)
    }

    /// Shown when automation would run a page command (its title) without an explicit focus request.
    static func pageCommandNeedsFocus(_ title: String) -> String {
        String(format: String(localized: "agentPane.pageCommand.needsFocus", defaultValue: "%@ requires focus.", bundle: .localizedModule), title)
    }

    /// Shown when Toggle Session Info runs with Session Info turned off in Settings.
    static var sessionInfoOff: String {
        String(localized: "agentPane.sessionInfo.off", defaultValue: "Session Info is turned off in Settings.", bundle: .localizedModule)
    }
}

extension AgentPaneHostError {
    /// What the page shows for `error`; anything but a host error reads as a
    /// timeout.
    static func userMessage(for error: any Error) -> String {
        // A host's own localized refusal (a remote machine's start refusal) is said as it is.
        if let refusal = error as? any AgentPaneHostRefusal { return refusal.userMessage }
        return switch error as? AgentPaneHostError {
        case .engineMissing:
            String(localized: "agentPane.error.notInstalled", defaultValue: "cmux couldn't find its agent service. Reinstall cmux to fix this.", bundle: .localizedModule)
        // The engine's log path is for a bug report, not the chat's line.
        case .engineFailed:
            String(localized: "agentPane.error.daemonFailed", defaultValue: "cmux couldn't start its agent service.", bundle: .localizedModule)
        case .engineStarting:
            String(localized: "agentPane.error.engineStarting", defaultValue: "The agent service is starting. This chat connects when it's up.", bundle: .localizedModule)
        case .timedOut, nil:
            String(localized: "agentPane.error.timedOut", defaultValue: "The agent service didn't answer in time.", bundle: .localizedModule)
        }
    }
}

extension AgentPaneDictation {
    static func deniedMessage(_ permission: DictationPermission) -> String {
        switch permission {
        case .microphone:
            String(localized: "agentPane.dictation.microphoneDenied", defaultValue: "Dictation needs microphone access. Turn it on for cmux in System Settings.", bundle: .localizedModule)
        case .speechRecognition:
            String(localized: "agentPane.dictation.speechDenied", defaultValue: "Dictation in this language needs speech recognition. Turn it on for cmux in System Settings.", bundle: .localizedModule)
        }
    }

    static var openSettingsTitle: String {
        String(localized: "agentPane.dictation.openSettings", defaultValue: "Open System Settings", bundle: .localizedModule)
    }

    static func failureMessage(_ failure: DictationFailure) -> String {
        switch failure {
        case .onDeviceRecognitionUnavailable:
            String(localized: "agentPane.dictation.languageUnavailable", defaultValue: "On-device dictation is not available for this language.", bundle: .localizedModule)
        case .modelDownloadFailed:
            // retry-prompt-ok: downloads a speech model (a download the person started)
            String(localized: "agentPane.dictation.modelDownloadFailed", defaultValue: "The speech model could not be downloaded. Try again when you are online.", bundle: .localizedModule)
        case .audioCaptureFailed:
            String(localized: "agentPane.dictation.noMicrophone", defaultValue: "No microphone is available.", bundle: .localizedModule)
        case .microphoneAccessDenied, .speechRecognitionAccessDenied, .transcriptionFailed:
            String(localized: "agentPane.dictation.failed", defaultValue: "Dictation stopped unexpectedly.", bundle: .localizedModule)
        }
    }
}

extension AgentPaneLoadingView {
    /// The pane's loading state, read by VoiceOver while the page loads and acpmux starts.
    static var label: String {
        String(localized: "agentPane.loading", defaultValue: "Loading agent chat", bundle: .localizedModule)
    }
}

extension AgentPaneModel {
    /// `github.repos.list` for a team with no cmux GitHub App installation (`github.not_connected`).
    static var gitHubNotConnectedMessage: String {
        String(localized: "agentPane.github.notConnected", defaultValue: "Connect GitHub to see your repositories.", bundle: .localizedModule)
    }

    /// A GitHub method that could not be answered (signed out, offline, or no App here).
    static var gitHubUnavailableMessage: String {
        // retry-prompt-ok: answers a GitHub action the person started (checkout, connect, write)
        String(localized: "agentPane.github.unavailable", defaultValue: "GitHub is unavailable. Try again.", bundle: .localizedModule)
    }

    /// Connect GitHub while a connection it can't resume is pending (started in Settings or in another launch).
    static var gitHubConnectPendingMessage: String {
        String(localized: "agentPane.github.connectPending", defaultValue: "Finish connecting GitHub in your browser.", bundle: .localizedModule)
    }

    /// The folder menu's Connect GitHub for a team whose installation was suspended or uninstalled (`needs_reauth`).
    static var gitHubReauthMessage: String {
        String(localized: "agentPane.github.reauth", defaultValue: "GitHub access was suspended or removed. Connect GitHub again.", bundle: .localizedModule)
    }

    /// The folder menu's Connect GitHub for a connection the server marked `error`.
    static var gitHubConnectionErrorMessage: String {
        // retry-prompt-ok: connecting GitHub is a sign-in
        String(localized: "agentPane.github.connectionError", defaultValue: "GitHub reported a problem with this connection. Try again later.", bundle: .localizedModule)
    }

    /// The folder menu's Connect GitHub after the API refused the link the person came back with (an expired state).
    static var gitHubLinkExpiredMessage: String {
        String(localized: "agentPane.github.linkExpired", defaultValue: "The link expired; connect again.", bundle: .localizedModule)
    }

    /// The folder menu after the person asked an organization's owners to install the App (GitHub's `setup_action=request`).
    static func gitHubRequestedMessage(owner: String?) -> String {
        guard let owner else {
            return String(localized: "agentPane.github.requested", defaultValue: "Asked the organization's owners to approve cmux. Its repositories appear here once they do.", bundle: .localizedModule)
        }
        return String(localized: "agentPane.github.requestedOwner", defaultValue: "Asked the owners of \(owner) to approve cmux. Its repositories appear here once they do.", bundle: .localizedModule)
    }

    /// Connect GitHub with no cmux account signed in and no sign-in to start (`github.signed_out`).
    static var gitHubSignedOutMessage: String {
        String(localized: "agentPane.github.signedOut", defaultValue: "Sign in to cmux to connect GitHub.", bundle: .localizedModule)
    }

    /// Connect GitHub where this Cloud service has no cmux GitHub App (`github.not_configured`).
    static var gitHubNotConfiguredMessage: String {
        String(localized: "agentPane.github.notConfigured", defaultValue: "GitHub isn't set up for this Cloud service yet.", bundle: .localizedModule)
    }

    static var repositoryURLInvalidMessage: String {
        String(localized: "agentPane.repo.invalidURL", defaultValue: "Enter an HTTPS repository URL.", bundle: .localizedModule)
    }

    static var repositoryURLCredentialsMessage: String {
        String(localized: "agentPane.repo.credentials", defaultValue: "Use a URL without credentials, query parameters, or a fragment.", bundle: .localizedModule)
    }

    static var repositoryDestinationTakenMessage: String {
        String(localized: "agentPane.repo.destinationTaken", defaultValue: "Another folder already uses this clone location.", bundle: .localizedModule)
    }

    static var repositoryCloneFailedMessage: String {
        String(localized: "agentPane.repo.cloneFailed", defaultValue: "Couldn’t clone the repository. Check the URL and your Git access, then try again.", bundle: .localizedModule)
    }

    /// `github.repos.checkout` could not clone `repo` on this Mac (`github.clone_failed`).
    static func gitHubCloneFailedMessage(_ repo: String) -> String {
        // retry-prompt-ok: cloning writes a repository to disk (a side effect the person started)
        String(format: String(localized: "agentPane.github.localCloneFailed",
                              defaultValue: "Couldn't clone %@ on this Mac. Check that GitHub can reach it, then try again.", bundle: .localizedModule), repo)
    }

    /// `github.repos.checkout` found every clone folder for `repo` taken by something else (`github.clone_no_folder`).
    static func gitHubCloneNoFolderMessage(_ repo: String) -> String {
        String(format: String(localized: "agentPane.github.localCloneNoFolder",
                              defaultValue: "Couldn't find a free folder for %@ in ~/cmux/repos.", bundle: .localizedModule), repo)
    }

    /// A chat here asked for a GitHub repository (`github:owner/name`) as its folder: only Cloud clones one.
    static var gitHubFolderCloudOnlyMessage: String {
        String(localized: "agentPane.github.cloudOnly", defaultValue: "Choose Cloud to start a chat in a GitHub repository.", bundle: .localizedModule)
    }
}
