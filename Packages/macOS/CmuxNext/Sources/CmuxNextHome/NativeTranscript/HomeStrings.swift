import CmuxHomeCore
import CmuxNextHomeModel
import Foundation

/// Every user-facing string of the Home module (Localizable.xcstrings). The
/// transcript's own strings are MessagesLab's (CmuxMessagesLab's catalogs).
enum HomeStrings {
    static var attachFiles: String { String(localized: "home.composer.attach", defaultValue: "Attach Files", bundle: .localizedModule) }
    static var attachPrompt: String { String(localized: "home.composer.attach.prompt", defaultValue: "Attach", bundle: .localizedModule) }
    static var removeAttachment: String {
        String(localized: "home.composer.attach.remove", defaultValue: "Remove Attachment", bundle: .localizedModule)
    }
    static var pastedItem: String { String(localized: "home.composer.attach.pasted", defaultValue: "Pasted item", bundle: .localizedModule) }
    static var attachFailed: String {
        String(localized: "home.composer.attach.failed", defaultValue: "The file couldn’t be attached.", bundle: .localizedModule)
    }
    /// While a drop's files are still on their way from their app (a screenshot thumbnail, Photos, a browser).
    static var attachPending: String {
        String(localized: "home.composer.attach.pending", defaultValue: "Adding the dropped files…", bundle: .localizedModule)
    }
    static func attachUnsupported(_ name: String) -> String {
        String(format: String(localized: "home.composer.attach.refused", defaultValue: "“%@” can’t be attached.", bundle: .localizedModule), name)
    }
    static func attachFolder(_ name: String) -> String {
        String(format: String(localized: "home.composer.attach.folder",
                              defaultValue: "“%@” is a folder. Attach the files in it, or a ZIP of the folder.", bundle: .localizedModule), name)
    }
    static func attachEmpty(_ name: String) -> String {
        String(format: String(localized: "home.composer.attach.empty", defaultValue: "“%@” is empty.", bundle: .localizedModule), name)
    }
    static func attachInvalidName(_ name: String) -> String {
        String(format: String(localized: "home.composer.attach.invalidName", defaultValue: "“%@” is not a valid file name.",
                              bundle: .localizedModule), name)
    }
    static func attachLocationNotRemoved(_ name: String) -> String {
        String(format: String(localized: "home.composer.attach.locationNotRemoved",
                              defaultValue: "Location data couldn’t be removed from “%@”, so it was not attached.", bundle: .localizedModule), name)
    }
    /// Why a send shows "Not Delivered": the refusal's own notice (``rejection(_:)``), which says
    /// why an owner took no files.
    static func notDeliveredReason(_ rejection: HomeRejection) -> String {
        Self.rejection(rejection)
    }
    /// Why an owner took no files, or nil for any other refusal. A file has nowhere to go on these
    /// owners, and a path on this Mac means nothing to them, so the person removes the attachments.
    private static func attachmentRefusalReason(_ rejection: HomeRejection) -> String? {
        switch rejection {
        // cmux Cloud keeps text only (`HomeSourceRouter.upload` names the Cloud owner).
        case .invalid("cloud_attachments_unsupported"):
            String(localized: "home.send.attachmentsCloud",
                   defaultValue: "cmux Cloud conversations keep text only, so files can’t be sent here. Remove the attachments and send again.",
                   bundle: .localizedModule)
        // A cmux daemon owner without `local-attachments-v1`: an older cmux on the machine that owns the conversation.
        case .invalid("attachments_unsupported"):
            String(localized: "home.send.attachmentsNeedNewerCmux",
                   defaultValue: "The cmux that owns this conversation is too old to store files. Update cmux there, or remove the attachments and send again.",
                   bundle: .localizedModule)
        // Any other owner with no file storage (`HomeSource.upload`'s default).
        case .invalid("attachments unsupported"):
            String(localized: "home.send.attachmentsUnsupported",
                   defaultValue: "This conversation doesn’t store files. Remove the attachments and send again.", bundle: .localizedModule)
        default: nil
        }
    }
    static var unanswered: String {
        String(localized: "home.send.unanswered", defaultValue: "A change may not have gone through. Check your connection.",
               bundle: .localizedModule)
    }
    /// The composer notice for a send the owner refused after it left the
    /// composer (a resumed upload, a resend).
    static func rejection(_ rejection: HomeRejection) -> String {
        if let reason = attachmentRefusalReason(rejection) { return reason }
        return switch rejection {
        case .notAuthorized:
            String(localized: "home.send.refused.notAuthorized", defaultValue: "You can’t send messages in this conversation.",
                   bundle: .localizedModule)
        case .rateLimited:
            // retry-prompt-ok: re-sending a message is a paid model turn
            String(localized: "home.send.refused.rateLimited", defaultValue: "Too many messages. Try again in a moment.", bundle: .localizedModule)
        case .ownerUnreachable, .indeterminate, .invalid:
            String(localized: "home.send.refused.generic", defaultValue: "A message couldn’t be sent.", bundle: .localizedModule)
        }
    }
    static func attachTooMany(_ limit: Int) -> String {
        String(format: String(localized: "home.composer.attach.tooMany", defaultValue: "Too many attachments. Limit: %lld.",
                              bundle: .localizedModule), limit)
    }
    /// The notice for each reason the data side refuses an attachment.
    static func attachmentRefusal(_ refusal: HomeAttachmentError, name: String? = nil) -> String {
        switch refusal {
        case .typeRefused(_, let file): attachUnsupported(name ?? file)
        case .folder(let file): attachFolder(name ?? file)
        case .empty(let file): attachEmpty(name ?? file)
        case .invalidName(let file): attachInvalidName(name ?? file)
        case .locationNotRemoved(let file): attachLocationNotRemoved(name ?? file)
        case .tooManyParts(let limit): attachTooMany(limit - 1)
        }
    }
    static var playVideo: String { String(localized: "home.video.play", defaultValue: "Play Video", bundle: .localizedModule) }
    static var pauseVideo: String { String(localized: "home.video.pause", defaultValue: "Pause Video", bundle: .localizedModule) }
    static var firstRunOpenTerminal: String {
        String(localized: "home.firstRun.openTerminal", defaultValue: "Open a terminal", bundle: .localizedModule)
    }
    static var firstRunStartAgent: String {
        String(localized: "home.firstRun.startAgent", defaultValue: "Start an agent", bundle: .localizedModule)
    }
    /// The first-run panel's title under the Chief's character (`HomeFirstRunHero`).
    static var firstRunHeroTitle: String {
        String(localized: "home.firstRun.hero.title", defaultValue: "Your Chief", bundle: .localizedModule)
    }
    /// What the Chief does today, under the title.
    static var firstRunHeroBody: String {
        String(localized: "home.firstRun.hero.body",
               defaultValue: "Tell it what you want done. It handles quick things itself and hands longer work to agents, each in its own workspace you can watch and join. It reports back here.",
               bundle: .localizedModule)
    }
    /// The Chief's first-open message above the hero: what Chief is, what it does with agents and
    /// workspaces, and how to start (`HomeFirstRunIntro`).
    static var firstRunIntro: String {
        String(localized: "home.firstRun.intro",
               defaultValue: "Hi, I'm Chief, your assistant in cmux. Tell me what you want done.\nI handle quick things myself. Bigger jobs go to agents, each in its own workspace you can watch and join.\nTo start, type below or pick a suggestion.",
               bundle: .localizedModule)
    }
    /// A new Chief's first message when the person has other Chiefs: it asks what to focus on.
    static var chiefIntroFocus: String {
        String(localized: "home.firstRun.introFocus",
               defaultValue: "Hi, I'm a new Chief. What should I focus on?\nTell me a project, a repo or a kind of work, and I'll stick to it so I don't overlap with your other Chiefs.",
               bundle: .localizedModule)
    }
    /// The text of the intro `kind` (``ChiefIntroStore`` picks it).
    static func chiefIntro(_ kind: ChiefIntroKind) -> String {
        switch kind {
        case .welcome: firstRunIntro
        case .askFocus: chiefIntroFocus
        }
    }
    /// The first-run row that shows the floating Chief pet (`home.toggleChiefPet`).
    static var firstRunShowPet: String {
        String(localized: "home.firstRun.showPet", defaultValue: "Show Chief Pet", bundle: .localizedModule)
    }
    /// The same row while the pet shows.
    static var firstRunHidePet: String {
        String(localized: "home.firstRun.hidePet", defaultValue: "Hide Chief Pet", bundle: .localizedModule)
    }
    /// The heading of the first-run "Switching" card (`HomeFirstRunSwitchCard`).
    static var switchKeysHeader: String {
        String(localized: "home.firstRun.switchKeys.header", defaultValue: "Switching", bundle: .localizedModule)
    }
    /// The card's button that hides it for good.
    static var switchKeysHide: String {
        String(localized: "home.firstRun.switchKeys.hide", defaultValue: "Hide", bundle: .localizedModule)
    }
    /// The one-line note when Mission Control's Switch to Desktop takes the tab keys.
    static var switchKeysDesktopConflict: String {
        String(localized: "home.firstRun.switchKeys.desktopConflict",
               defaultValue: "Mission Control uses these keys to switch desktops.", bundle: .localizedModule)
    }
    /// The note's button: opens System Settings > Keyboard > Keyboard Shortcuts.
    static var switchKeysOpenSettings: String {
        String(localized: "home.firstRun.switchKeys.openSettings", defaultValue: "Keyboard Shortcuts…", bundle: .localizedModule)
    }
    /// The heading over the first-run panel's agent rows.
    static var firstRunAgentsHeader: String {
        String(localized: "home.firstRun.agents", defaultValue: "Your agents", bundle: .localizedModule)
    }
    /// One short word for what an agent row's agent is doing.
    static func firstRunAgentStatus(_ status: HomeAgentGlance.Status) -> String {
        switch status {
        case .needsYou: String(localized: "home.firstRun.agent.needsYou", defaultValue: "Needs you", bundle: .localizedModule)
        case .failed: String(localized: "home.firstRun.agent.failed", defaultValue: "Failed", bundle: .localizedModule)
        case .done: String(localized: "home.firstRun.agent.done", defaultValue: "Done", bundle: .localizedModule)
        case .idle: String(localized: "home.firstRun.agent.idle", defaultValue: "Idle", bundle: .localizedModule)
        case .working: String(localized: "home.firstRun.agent.working", defaultValue: "Working", bundle: .localizedModule)
        }
    }
    /// VoiceOver's words for the header's faces: who else has the conversation open.
    static func alsoHere(_ names: String) -> String {
        String(format: String(localized: "home.header.alsoHere", defaultValue: "Also here: %@", bundle: .localizedModule), names)
    }
    static var conversations: String { String(localized: "home.list.title", defaultValue: "Conversations", bundle: .localizedModule) }

    // MARK: A Chief's sign-in card (cmux issue 25830)

    /// The Secure Store sheet's title: "Add Your Sign-In for linkedin.com".
    static func chiefSignInTitle(_ site: String) -> String {
        String(format: String(localized: "home.card.signIn.sheet.title", defaultValue: "Add Your Sign-In for %@", bundle: .localizedModule), site)
    }
    static var chiefSignInMessage: String {
        String(localized: "home.card.signIn.sheet.message",
               defaultValue: "It is saved in this Mac’s keychain. cmux fills it into the page for the Chief; the password never goes into the chat.",
               bundle: .localizedModule)
    }
    static var chiefSignInUsername: String {
        String(localized: "home.card.signIn.sheet.username", defaultValue: "Username or email", bundle: .localizedModule)
    }
    static var chiefSignInPassword: String {
        String(localized: "home.card.signIn.sheet.password", defaultValue: "Password", bundle: .localizedModule)
    }
    static var chiefSignInSave: String {
        String(localized: "home.card.signIn.sheet.save", defaultValue: "Save", bundle: .localizedModule)
    }
}
