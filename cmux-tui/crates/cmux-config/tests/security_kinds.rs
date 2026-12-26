//! A new setting of a kind that holds power on this machine is decided by name: only the person here
//! changes it (`agent: "person"` in `schemas/settings/source/agent-policy/<key>.json`), or it is
//! named open below. A key that is neither fails here, so none stays open by accident.

use std::collections::BTreeSet;

use cmux_config::Schema;

/// Words of a key (`agents.providers.claude.args` has `args`) that name what another program could
/// use: what runs and with which folders and environment, where data and code come from and go to,
/// who gets in, and what is allowed without asking.
const KINDS: &[&str] = &[
    "access",
    "additional",
    "allow",
    "allowed",
    "approval",
    "approve",
    "args",
    "consent",
    "cookie",
    "cookies",
    "directories",
    "env",
    "exclude",
    "export",
    "handoff",
    "helper",
    "helpers",
    "home",
    "host",
    "hosts",
    "import",
    "join",
    "localhost",
    "lockdown",
    "mcp",
    "network",
    "opener",
    "org",
    "orgs",
    "pair",
    "pairing",
    "password",
    "passwords",
    "path",
    "paths",
    "permission",
    "permissions",
    "proxy",
    "remote",
    "replica",
    "roots",
    "sandbox",
    "secret",
    "server",
    "servers",
    "share",
    "sharing",
    "shell",
    "signed",
    "sources",
    "ssh",
    "tailnet",
    "token",
    "trust",
    "unlock",
    "update",
    "updates",
    "url",
    "urls",
    "viewing",
    "web",
    "without",
    "writable",
];

/// Keys of these kinds that a terminal's `--origin user` may change too. Agents and scripts still
/// may not change one whose policy refuses them.
const OPEN: &[&str] = &[
    "agentPane.display.ownHarnessUpdatesOnly",
    "agentPane.display.sessionInfo.sections.sources",
    "agentPane.images.remote",
    "agentPane.links.outsideRoots",
    "agents.chats.roots",
    "agents.cmuxMcp",
    "agents.cmuxMcpClaude",
    "agents.cmuxMcpCodex",
    "agents.envExclude",
    "app.hideDockIconWithoutWindows",
    "appearance.homeCardStyle",
    "appearance.surfaces.home.color",
    "appearance.surfaces.home.opacity",
    "browser.hostsToOpenInEmbeddedBrowser",
    "browser.import.cookieBanner",
    "browser.import.cookieSync",
    "browser.learnedWebKitSites",
    "browser.omnibar.remoteSuggestions",
    "browser.omnibar.showFullURLs",
    "browser.passwords.generate",
    "browser.passwords.offerToSave",
    "browser.remoteLocalhost",
    "browser.toolbar.home",
    "browser.urlsToAlwaysOpenExternally",
    "diagnostics.shareInstallCounts",
    "editor.bracketPairColorization.enabled",
    "editor.importFrom",
    "feed.agentPermissionPrompts",
    "labs.bundledCodexAppServer",
    "labs.voiceRoomURL",
    "markdown.remoteImages",
    "notifications.delivery.permissionRequest",
    "notifications.sources.agent.dismissal",
    "notifications.sources.cli.dismissal",
    "notifications.sources.terminal.dismissal",
    "remote.screenSharingProfile",
    "remote.ultra",
    "remoteDesktop.maxBitrateMbps",
    "remoteDesktop.maxFps",
    "remoteDesktop.quality",
    "remoteDesktop.sharpLinuxText",
    "sidebar.bottomBandMaxShare",
    "sidebar.topBandMaxShare",
    "tabs.shellIconTheme",
    "transport.tailnetCarrier",
    "ui.animations.home",
    "ui.animations.web",
    "updates.automatic",
    "updates.checkExtensions",
    "updates.checkIntervalSeconds",
    "updates.idleInstallMaxWaitSeconds",
    "updates.idleInstallQuietSeconds",
    "updates.installOnQuit",
    "updates.installWhenIdleMinutes",
    "updates.keepPreviousVersions",
    "updates.meteredNetwork",
    "updates.notify",
    "updates.oneClickInstall",
    "updates.showFeatureTips",
    "updates.showWhatsNew",
    "updates.whatsNewInstall",
];

/// The words of a key, lower case: each part, split at each capital that follows a small letter.
fn words(key: &str) -> Vec<String> {
    let mut words = Vec::new();
    for part in key.split('.') {
        let mut word = String::new();
        for c in part.chars() {
            if c.is_uppercase() && word.chars().next_back().is_some_and(|last| !last.is_uppercase())
            {
                words.push(std::mem::take(&mut word).to_lowercase());
            }
            word.push(c);
        }
        words.push(word.to_lowercase());
    }
    // `home.*` is cmux's Home page, not a home folder.
    if words.first().is_some_and(|word| word == "home") {
        words.remove(0);
    }
    words
}

#[test]
fn a_setting_of_a_security_kind_is_protected_or_named_open() {
    let schema = Schema::embedded();
    let kinds: BTreeSet<&str> = KINDS.iter().copied().collect();
    let open: BTreeSet<&str> = OPEN.iter().copied().collect();
    assert_eq!(open.len(), OPEN.len(), "a key is named open twice");
    let undecided: Vec<&str> = schema
        .rows
        .iter()
        .filter(|row| row.agent_refusal.as_deref() != Some("person"))
        .filter(|row| words(&row.key).iter().any(|word| kinds.contains(word.as_str())))
        .map(|row| row.key.as_str())
        .filter(|key| !open.contains(key))
        .collect();
    assert!(
        undecided.is_empty(),
        "decide these settings: give each `agent: \"person\"` in its agent-policy file (only the \
         person at the machine changes it), or name it in OPEN here: {undecided:#?}"
    );
    let stale: Vec<&&str> = open
        .iter()
        .filter(|key| {
            !schema
                .rows
                .iter()
                .any(|row| row.key == **key && row.agent_refusal.as_deref() != Some("person"))
        })
        .collect();
    assert!(stale.is_empty(), "named open, but protected or gone: {stale:?}");
}
