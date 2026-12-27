public import CmuxNextPageContract
public import Foundation
public import CmuxNextSettings

public nonisolated extension PageDescriptor {
    /// The Cloud app page (`cmux/cloud`, plans/cmux-next/cloud-app.md L7; React page by the Cloud
    /// lead). Deleting, publishing, firewall changes, billing, sign-in/out and connect run only
    /// through the native confirmation.
    static let cloud = PageDescriptor(
        id: "cmux.cloud", resource: "cloud", namespaces: ["cmux.cloud."],
        nativeOps: [PageNativeOp.actionRun, PageNativeOp.clipboardWrite],
        actions: ["cloudPreviewShare", "cloudPreviewRevoke", "billing.openPortal"],
        confirmedOps: [
            "cmux.cloud.machine.delete": .delete, "cmux.cloud.snapshot.delete": .delete,
            // Automatic cleanup: archive and delete removes the machine (its disk kept as an archive);
            // restore makes a machine from an archive (a money op, titled with the machine's name).
            "cmux.cloud.machine.archive_delete": .delete, "cmux.cloud.snapshot.restore": .custom,
            "cmux.cloud.publication.delete": .delete, "cmux.cloud.firewall.delete": .delete,
            "cmux.cloud.publication.create": .custom, "cmux.cloud.firewall.create": .custom,
            "cmux.cloud.billing.open": .custom, "cmux.cloud.auth.sign_in": .custom,
            "cmux.cloud.auth.sign_out": .custom, "cmux.cloud.machine.connect": .custom,
        ],
        clickRunsOps: ["cmux.cloud.billing.open", "cmux.cloud.auth.sign_in", "cmux.cloud.auth.sign_out",
                       "cmux.cloud.machine.connect"],
        // RFD 0132: why each sheet a click still meets stays. cmux webviews' cloud-ergonomics probe reads this
        // list from this file (cloudErgonomics/confirms.ts), so keep it a literal here.
        confirmGuards: [
            "cmux.cloud.machine.delete": .irreversible, "cmux.cloud.snapshot.delete": .irreversible,
            "cmux.cloud.machine.archive_delete": .irreversible, "cmux.cloud.publication.delete": .irreversible,
            "cmux.cloud.snapshot.restore": .spends,
            "cmux.cloud.publication.create": .exposes, "cmux.cloud.firewall.create": .exposes,
            "cmux.cloud.firewall.delete": .exposes,
        ])

    /// The Settings page (R82: the only Settings UI). Its `cmux.settings.` ops and the native
    /// preview and sound ops share the namespace; the page may run only its own actions and the
    /// sections' buttons, and writes the pasteboard for a row's Copy Setting Key.
    // Agents > Chiefs draws the Chief editor: the Chief owner through the host's page relay
    // (`cmux.chief.profile.`) and the harness center (`cmux.chief.backend.`), as Home does.
    // These notes sit above the call: gallery-coverage reads the id right after the open parenthesis.
    static let settings = PageDescriptor(
        id: "cmux.settings", resource: "settings", namespaces: ["cmux.settings.", "cmux.chief.profile.", "cmux.chief.backend.", "cmux.cloud."],
        nativeOps: [PageNativeOp.actionRun, PageNativeOp.clipboardWrite],
        actions: Set<String>(["palette.openCmuxSettingsFile", "openSettings", "browserProfile.new", "browserProfile.rename",
                  "browserProfile.setColor", "browserProfile.clearColor", "browserProfile.setIcon", "browserProfile.clearIcon",
                  "browserProfile.manageExtensions", "browserProfile.delete", "browserProfile.clearBrowsingData",
                  "reloadConfiguration",
                  // Machines > Add Server… opens the Add Server card (no code: the page never approves).
                  "server.addServer",
                  // Machines > Add Device… opens the one Add Device card (add-device-DESIGN.md).
                  "device.add",
                  // Labs preview in Devices: reuse the remote host picker and workspace group.
                  "remote.newGroup",
                  // Agents > Computer Use card (ComputerUseSetup).
                  "palette.computerUse.setup", "palette.computerUse.accessibility", "palette.computerUse.screenRecording", "palette.computerUse.restart",
                  // Settings › Computer Use › Saved Approvals (the person's own forget / always / never).
                  "computerUse.approval.forget", "computerUse.approval.set",
                  // Settings › Import's cards (CmuxNextImportCards): a card's button, and Import from Browser.
                  "import.card", "importFromBrowser",
                  // Settings › Accounts › Billing: Manage Billing (portal) and Choose Plan / Upgrade (checkout).
                  "billing.openPortal", "palette.pro.upgrade",
                  // A search no setting matches: Ask cmux to do this opens the Customize chat with the words.
                  "customize.open"])
            .union(settingsSectionActions),
        // Grant Access on the Computer Use card is the person's own click: only that starts the grant's
        // Allow in the guided window (OnboardingService.showComputerUse, `byPerson`); script alone opens it only.
        // The click must be the HID system's (`personBackedActions`): a posted click on Grant Access is refused.
        gestureActions: ["remote.newGroup", "palette.computerUse.accessibility", "palette.computerUse.screenRecording"],
        personBackedActions: ["palette.computerUse.accessibility", "palette.computerUse.screenRecording"],
        confirmedOps: [
            "cmux.cloud.machine.delete": .delete,
            "cmux.cloud.snapshot.delete": .delete,
            "cmux.cloud.machine.archive_delete": .delete,
            "cmux.cloud.snapshot.restore": .custom,
            "cmux.cloud.machine.connect": .custom,
        ],
        clickRunsOps: ["cmux.cloud.machine.connect"],
        confirmGuards: [
            "cmux.cloud.machine.delete": .irreversible,
            "cmux.cloud.snapshot.delete": .irreversible,
            "cmux.cloud.machine.archive_delete": .irreversible,
            "cmux.cloud.snapshot.restore": .spends,
        ],
        dynamicPrefixes: ["backdrop", "museum", "icon", "symbol", "symbol-bold", "chat-font"], ownsSearchField: true, acceptsFirstMouse: false)

    /// The App Store page (react-pages.md 3). Install, update, Remove, `set` and allowing a scope pass
    /// the host's native sheet before they reach the owner (the app's ConfirmingPageProvider); Open
    /// runs the registry action `app.open` (a host verb, cx-hnmbt.13); the Customize cmux… card runs
    /// `openSettings` on Settings > Customize (`setting: card.customizeChecklist`).
    /// Its icons are the host's drawings (``AppsPageNativeOps/glyphPrefix``). A click on Open is the
    /// person's own `app.open` (`gestureActions`): it opens the app as their Cmd-T would, where a page
    /// script's run gets no view change (a real build: the Clock's Open opened nothing).
    static let apps = PageDescriptor(
        id: "cmux.apps", resource: "apps", namespaces: ["cmux.apps."], nativeOps: [PageNativeOp.actionRun],
        actions: ["app.open", "openSettings"], gestureActions: ["app.open"], dynamicPrefixes: [AppsPageNativeOps.glyphPrefix])

    /// The buttons at the end of each Settings section (`SettingsSchema.actions(in:)`), which the
    /// page runs through cmux.app.action.run with origin page (the actions' own rules still apply).
    static let settingsSectionActions: Set<String> = Set(SettingsSection.allCases.flatMap { section in
        SettingsSchema.actions(in: section).map(\.rawValue)
    })

    /// The changelog page (R114): signed release notes, read only. Its only native op runs a
    /// highlight's "Try it", and only for an action in ``changelogTryItActions``: the signed
    /// notes may name an action id, never a command or a URL. Its one network source is the
    /// nightly reels' folder (``changelogReelSource``), so the update's reel plays in the page.
    /// A highlight's PR chip opens its link through the owner's `cmux.changelog.browser.openIn`,
    /// which takes only https and spends the person's gesture (ChangelogPageProvider).
    static let changelog = PageDescriptor(
        id: "cmux.changelog", resource: "changelog", namespaces: ["cmux.changelog."],
        nativeOps: [PageNativeOp.actionRun], actions: changelogTryItActions,
        csp: PageCSP(media: ["data:", changelogReelSource]))

    /// The GitHub page (webviews/src/pages/github, its owner CmuxNextGitHubViewer's GitHubPageProvider): a pull
    /// request drawn from the app's pull request cache, with no github.com page load. One tab per workspace, which
    /// every pull request link of a chat moves to its own route (`#/pull?url=`), so a second link is a route change
    /// in a page already running, never a new tab or a new web page.
    /// Its only remote images are the ones GitHub's own rendering of a body points at (`bodyHTML`), which
    /// go through GitHub's image proxy: camo for an outside image, so its host never sees the reader,
    /// and the signed links of images people attached. No other host loads.
    static let github = PageDescriptor(
        id: "cmux.github", resource: "github", namespaces: ["cmux.github."], csp: PageCSP(image: githubImageSources))

    static let githubImageSources = [
        "https://camo.githubusercontent.com", "https://private-user-images.githubusercontent.com",
        "https://user-images.githubusercontent.com", "https://avatars.githubusercontent.com",
    ]

    /// Page Info's windows (webviews/src/pages/site-settings, site-data, certificate), each in a
    /// native window CmuxNextBrowser's PageInfoWindows owns: `cmux.<page>.state` brings the
    /// window's state; the page sends its commands and its content height.
    static let siteSettings = PageDescriptor(id: "cmux.site-settings", resource: "site-settings", namespaces: ["cmux.site-settings."])
    static let siteData = PageDescriptor(id: "cmux.site-data", resource: "site-data", namespaces: ["cmux.site-data."])
    static let certificate = PageDescriptor(id: "cmux.certificate", resource: "certificate", namespaces: ["cmux.certificate."])

    /// Where the nightly publishes each build's reel (`ReleaseMediaStore.reelBase`): the changelog
    /// page's `media-src`, a folder, so nothing else on that host plays.
    static let changelogReelSource = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/nightly-next/"

    /// The actions a changelog "Try it" may run (compiled in, reviewed with each addition).
    static let changelogTryItActions: Set<String> = [
        "palette.checkForUpdates", "openSettings", "palette.searchShortcuts", "palette.newAgentChat",
        "home.show", "appStore.show", "newBrowserWorkspace", "space.new", "renameWorkspace", "liveWeb.start",
    ]

    /// The Files tree beside a chat (cx-p4rt): one folder, read only. `cmux.files.` lists it and
    /// opens a file; the only native op copies a path.
    static let files = PageDescriptor(
        id: "cmux.files", resource: "files", namespaces: ["cmux.files."], nativeOps: [PageNativeOp.clipboardWrite])

    /// The Tasks page (webviews/src/pages/tasks, plans/cmux-next/tasks.md section 14). Its `cmux.tasks.` ops go
    /// to the daemon, which relays them to the local Tasks owner (cmux-tui/spec/page-router.md, routed namespace
    /// `tasks`); its only native op writes the pasteboard (Copy Command when no owner runs).
    static let tasks = PageDescriptor(
        id: "cmux.tasks", resource: "tasks", namespaces: ["cmux.tasks."], nativeOps: [PageNativeOp.clipboardWrite])

    /// The History page (react-pages.md 2). Its `cmux.history.cookie_backups.` ops are the app's
    /// (the Keychain-encrypted cookie backups); the rest are the daemon's history module.
    static let history = PageDescriptor(
        id: "cmux.history", resource: "history", namespaces: ["cmux.history."],
        nativeOps: [PageNativeOp.actionRun, PageNativeOp.clipboardWrite], actions: ["history.open"])

    /// The Feed page (plans/cmux-next/feed-page.md): Chief Home's pinned Needs you
    /// (`#/needs-you`) and, with `experiments.feed` on, the Feed top page (`#/inbox`, its
    /// sidebar item and `feed.show`); the right sidebar's Feed (`#/list`) has no entry point now. Its `cmux.feed.` ops go to the daemon's feed
    /// client; it opens an item and runs a GitHub action through the host's actions, and Add
    /// Connection opens Settings > Notifications at `feed.github.enabled` (`openSettings`). In
    /// Chief, `cmux.settings.hub.` draws and answers the integrations hub's approvals
    /// (CmuxNextAgentIntegrations `SettingsIntegrationsHub`).
    static let feed = PageDescriptor(
        id: "cmux.feed", resource: "feed", namespaces: ["cmux.feed.", "cmux.settings.hub."],
        nativeOps: [PageNativeOp.actionRun, PageNativeOp.clipboardWrite],
        actions: ["feed.openItem", "feed.githubAction", "openSettings"])
    /// The Forum page (`experiments.forum`, a top page): the daemon's forum threads through the
    /// page relay (`cmux.forum.` -> `forum.*`, page-router `forum`).
    static let forum = PageDescriptor(id: "cmux.forum", resource: "forum", namespaces: ["cmux.forum."])
    /// The Stashed Tabs page (`cmux://stashed`, a top page): the daemon's stashes (`stash-v1`). The
    /// command `open` with text `import` opens its OneTab paste box (Import from OneTab…).
    static let stash = PageDescriptor(
        id: "cmux.stash", resource: "stash", namespaces: ["cmux.stash."],
        commands: PageNativeOp.commands.union(["open"]), ownsSearchField: true)
}
