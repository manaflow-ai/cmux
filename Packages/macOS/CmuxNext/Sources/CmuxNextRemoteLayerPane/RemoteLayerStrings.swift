import Foundation

/// Strings of the any-content pane (Resources/Localizable.xcstrings).
nonisolated enum RemoteLayerStrings {
    private static func t(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }

    static var openAtLaunch: String { t("remoteLayer.openAtLaunch", "Open at Launch") }
    static var forcedToQuit: String { t("remoteLayer.forcedToQuit", "forced to quit") }
    static var didNotConnect: String {
        t("remoteLayer.didNotConnect", "it never connected to cmux; it may not support cmux panes")
    }
    /// The sample helper's name in Settings > Helper Apps and the palette's Open Helper….
    static var sampleName: String { t("remoteLayer.sample.name", "Sample Helper") }
    static var tabTitle: String { t("remoteLayer.tab.title", "Helper") }
    static var emptyTitle: String { t("remoteLayer.empty.title", "No helper") }
    static var emptyDetail: String { t("remoteLayer.empty.detail", "Choose a helper app to show its window in this pane.") }
    static var chooseHelper: String { t("remoteLayer.empty.choose", "Choose Helper…") }
    static var chooseMessage: String { t("remoteLayer.choose.message", "Choose a helper app built with the cmux pane SDK.") }
    static var pausedDetail: String { t("remoteLayer.paused.detail", "This helper was open before cmux restarted.") }
    static func start(_ name: String) -> String { String(format: t("remoteLayer.paused.start", "Start %@"), name) }
    static func starting(_ name: String) -> String { String(format: t("remoteLayer.starting", "Starting %@…"), name) }
    static func notResponding(_ name: String) -> String { String(format: t("remoteLayer.hang.title", "%@ is not responding"), name) }
    static var notRespondingDetail: String {
        t("remoteLayer.hang.detail", "It runs in its own process, so cmux keeps working. Wait for it, or force it to quit.")
    }
    static var forceQuit: String { t("remoteLayer.hang.forceQuit", "Force Quit") }
    static func crashed(_ name: String) -> String { String(format: t("remoteLayer.crash.title", "%@ quit unexpectedly"), name) }
    static func crashedDetail(_ reason: String) -> String {
        String(format: t("remoteLayer.crash.detail", "The helper ended (%@). cmux and your other panes are unaffected."), reason)
    }
    /// Why a second pane of a version 1 helper ends: that helper shows one pane at a time.
    static var legacyOneSurface: String {
        t("remoteLayer.crash.legacyOneSurface", "this version of the helper shows one pane at a time")
    }
    static func quit(_ name: String) -> String { String(format: t("remoteLayer.quit.title", "%@ quit"), name) }
    static var quitDetail: String { t("remoteLayer.quit.detail", "The helper closed its window.") }
    static var reopen: String { t("remoteLayer.reopen", "Reopen") }
    static func notAdded(_ name: String) -> String { String(format: t("remoteLayer.blocked.notAdded", "%@ isn’t added to cmux"), name) }
    static var notAddedDetail: String {
        t("remoteLayer.blocked.notAddedDetail", "cmux shows only helper apps you add. A helper sees what you type in its pane.")
    }
    static var add: String { t("remoteLayer.blocked.add", "Add…") }
    static func notSigned(_ name: String) -> String { String(format: t("remoteLayer.blocked.notSigned", "cmux can’t show %@"), name) }
    static var notSignedDetail: String {
        t("remoteLayer.blocked.notSignedDetail", "It isn’t signed. cmux shows only signed apps; codesign --sign - signs one on this Mac.")
    }
    static func notSealed(_ name: String) -> String { String(format: t("remoteLayer.blocked.notSealed", "Show %@ this time?"), name) }
    static var notSealedDetail: String {
        t("remoteLayer.blocked.notSealedDetail",
          "macOS doesn’t check the code it loads, so cmux asks each time it starts. Signing it with codesign --options runtime ends that.")
    }
    static var showOnce: String { t("remoteLayer.blocked.showOnce", "Show Once…") }
    static func notAllowedSource(_ name: String) -> String {
        String(format: t("remoteLayer.blocked.notAllowedSource", "%@ is blocked by helper trust settings"), name)
    }
    static var notAllowedSourceDetail: String {
        t("remoteLayer.blocked.notAllowedSourceDetail",
          "Only sealed helpers signed with Developer ID can run.")
    }

    // The approval card (RemoteLayerApprovalPrompt).
    static func approvalTitle(_ name: String) -> String { String(format: t("remoteLayer.approval.title", "Add “%@” to cmux?"), name) }
    static func approvalChangedTitle(_ name: String) -> String { String(format: t("remoteLayer.approval.changedTitle", "“%@” changed"), name) }
    static func approvalSignedBy(_ developer: String, team: String) -> String {
        String(format: t("remoteLayer.approval.signedBy", "Signed by %1$@ (%2$@)."), developer, team)
    }
    static var approvalBuiltHere: String { t("remoteLayer.approval.builtHere", "Built on this Mac, not by a registered developer.") }
    static var approvalAskedByPerson: String { t("remoteLayer.approval.askedByPerson", "You chose it in a pane.") }
    static var approvalAskedTerminal: String { t("remoteLayer.approval.askedTerminal", "A command in a cmux terminal asked.") }
    static func approvalAskedInside(_ name: String) -> String {
        String(format: t("remoteLayer.approval.askedInside", "%@ asked, from a cmux terminal."), name)
    }
    static func approvalAskedOutside(_ name: String) -> String {
        String(format: t("remoteLayer.approval.askedOutside", "%@ asked, from outside cmux."), name)
    }
    static var approvalGives: String { t("remoteLayer.approval.gives", "It will show in a pane and see what you type there.") }
    static var approvalChangedGives: String {
        t("remoteLayer.approval.changedGives", "Its code isn’t the build you added. Show this build from now on?")
    }
    static var approvalPathLabel: String { t("remoteLayer.approval.path", "App") }
    static var approvalAdd: String { t("remoteLayer.approval.add", "Add") }
    static var approvalAllowChange: String { t("remoteLayer.approval.allowChange", "Show New Build") }
    static var approvalNotNow: String { t("remoteLayer.approval.notNow", "Not Now") }
    static func approvalOnceTitle(_ name: String) -> String { String(format: t("remoteLayer.approval.onceTitle", "Show “%@” this time?"), name) }
    static var approvalOnceGives: String {
        t("remoteLayer.approval.onceGives",
          "macOS doesn’t check the code it loads, so this may not be the code you added. It will see what you type until it quits.")
    }
    // What a helper that asks to use cmux itself gets (``RemoteLayerCode/statedAccess``): one more sentence on the same
    // card. All of the card's wording about access is here.
    static var approvalGivesSee: String {
        t("remoteLayer.approval.givesSee", "It can also see your workspaces, tabs and agent status.")
    }
    static var approvalGivesControl: String {
        t("remoteLayer.approval.givesControl", "It can also read and type into your terminals and chats, and run commands.")
    }
    static var approvalOnceNoAccess: String { t("remoteLayer.approval.onceNoAccess", "It can’t use cmux this time.") }
    // A helper already added that asks for more.
    static func approvalAccessTitleSee(_ name: String) -> String {
        String(format: t("remoteLayer.approval.accessTitleSee", "Let “%@” see your cmux layout?"), name)
    }
    static func approvalAccessTitleControl(_ name: String) -> String {
        String(format: t("remoteLayer.approval.accessTitleControl", "Let “%@” control cmux?"), name)
    }
    static var approvalAccessSee: String {
        t("remoteLayer.approval.accessSee", "It can see your workspaces, tabs and agent status.")
    }
    static var approvalAccessControl: String {
        t("remoteLayer.approval.accessControl", "It can read and type into your terminals and chats, and run commands.")
    }
    static var approvalAllow: String { t("remoteLayer.approval.allow", "Allow") }
    static var approvalShowOnce: String { t("remoteLayer.approval.showOnce", "Show Once") }
    // Preview: a new build of a helper built on this Mac, before the person uses it.
    static var previewNotice: String { t("remoteLayer.preview.notice", "Preview of a new build. Your typing and clicks don’t reach it.") }
    /// The same, for a build whose code is not sealed: using it does not end cmux's question at each start.
    static var previewNoticeNotSealed: String {
        t("remoteLayer.preview.noticeNotSealed",
          "Preview of a new build. Your typing and clicks don’t reach it. macOS doesn’t check the code it loads, so cmux asks at each start.")
    }
    static var previewUse: String { t("remoteLayer.preview.use", "Use This Build") }

    // A helper taking cmux's shortcuts (RemoteLayerPaneShortcuts): the card that asks, and the pane's bar.
    static func shortcutsTitle(_ name: String) -> String {
        String(format: t("remoteLayer.shortcuts.title", "Let “%@” use cmux’s keyboard shortcuts?"), name)
    }
    static func shortcutsChanges(_ name: String) -> String {
        String(format: t("remoteLayer.shortcuts.changes",
                         "While its pane has the keyboard, cmux’s shortcuts stop working there: keys such as ⌘W, ⌘T, ⌘D and ⌘1 to ⌘9 go to %@ instead."), name)
    }
    static func shortcutsWayOut(key: String) -> String {
        String(format: t("remoteLayer.shortcuts.wayOut",
                         "%@ always gives them back to cmux. A bar on the pane shows while the app has them; Stop Allowing there turns this off."), key)
    }
    static var shortcutsAllow: String { t("remoteLayer.shortcuts.allow", "Allow") }
    static func shortcutsWithHelper(_ name: String, key: String) -> String {
        String(format: t("remoteLayer.shortcuts.bar.helper",
                         "%1$@ gets cmux’s shortcuts while this pane has the keyboard. Press %2$@ to give them back to cmux."), name, key)
    }
    static var shortcutsReturned: String {
        t("remoteLayer.shortcuts.bar.returned", "cmux has its shortcuts back until you leave this pane and return.")
    }
    static var shortcutsResume: String { t("remoteLayer.shortcuts.bar.resume", "Resume") }
    static var shortcutsStop: String { t("remoteLayer.shortcuts.bar.stop", "Stop Allowing") }
}
