//! What the classic iOS app (`ios/`, the same bundle id, com.cmux.app) left on a
//! phone that updates to cmux-next-ios, and what to do with it.
//!
//! An App Store update keeps the app's Keychain items and its UserDefaults. The
//! classic app's items sit in the same default Keychain access group
//! (`<team>.<bundle id>`) the NEXT app signs with first, so NEXT can see them. It
//! uses none of them: its Stack tokens live under `<bundle id>.auth`, its device
//! ids under `dev.cmux.mobile.device`, its settings under `cmuxMobile.`, `cnx.`
//! and a few `cmux.` namespaces of its own (chat, Chief, screen sharing). Nothing
//! here is migrated: the person signs in again (a clean sign-in, never a stale
//! classic session), and the classic items are deleted once.
//!
//! The decision is this module's; Swift (`ClassicLeftovers`, CmuxMobileLive) only
//! lists what is there, deletes what the plan names and records that it ran.
//! The rules are explicit on purpose:
//!
//! - Only names the classic app is known to write are deleted (a fixed list of
//!   Keychain services, UserDefaults keys and classic-only settings namespaces,
//!   read from `ios/`). Never a whole `cmux.` sweep: NEXT keeps settings there.
//! - Names NEXT owns are never deleted, even if a classic rule would match.
//! - Anything else (unknown, malformed, a system framework's key) is left alone
//!   and only counted.
//! - A Keychain that cannot be read yet (a background launch before the first
//!   unlock) plans nothing and asks to run again on the next launch.

/// One generic-password item as the Keychain listed it. Either attribute may be
/// missing or not UTF-8 (Swift passes `None` then).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct KeychainLeftover {
    pub service: Option<String>,
    pub account: Option<String>,
}

/// A Keychain delete: the service, and the account when the item had one.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, uniffi::Record)]
pub struct KeychainDelete {
    pub service: String,
    pub account: Option<String>,
}

/// What to do on this launch.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ClassicCleanupPlan {
    /// Classic Keychain items to delete, sorted.
    pub keychain_deletes: Vec<KeychainDelete>,
    /// Classic UserDefaults keys to remove, sorted.
    pub defaults_deletes: Vec<String>,
    /// Items and keys left alone: NEXT's own, or not known to be classic.
    pub kept: u32,
    /// Whether to record that the cleanup ran. False only when the Keychain could
    /// not be read: the next launch tries again.
    pub mark_done: bool,
}

/// The UserDefaults key that records the cleanup ran (NEXT's own prefix, so the
/// cleanup never removes it).
pub const CLASSIC_CLEANUP_MARKER: &str = "cmuxMobile.classicLeftovers.cleaned";
/// The marker's value; a later version of these rules bumps it to run again.
pub const CLASSIC_CLEANUP_VERSION: i64 = 1;

/// The marker key, for Swift.
#[uniffi::export]
pub fn classic_cleanup_marker_key() -> String {
    CLASSIC_CLEANUP_MARKER.to_owned()
}

/// Whether this launch should run the cleanup: the marker is missing, not a
/// number, or from an older version of the rules.
#[uniffi::export]
pub fn classic_cleanup_due(marker: Option<i64>) -> bool {
    marker.is_none_or(|stored| stored < CLASSIC_CLEANUP_VERSION)
}

/// The marker value to store once a plan with `mark_done` ran.
#[uniffi::export]
pub fn classic_cleanup_version() -> i64 {
    CLASSIC_CLEANUP_VERSION
}

/// The plan for this launch. `bundle_id` is the running app's
/// (`Bundle.main.bundleIdentifier`); `keychain` is every generic-password item
/// the app can see, or `None` when the Keychain could not be read;
/// `defaults_keys` are the keys of the app's own UserDefaults domain.
#[uniffi::export]
pub fn classic_cleanup_plan(
    bundle_id: String,
    keychain: Option<Vec<KeychainLeftover>>,
    defaults_keys: Vec<String>,
) -> ClassicCleanupPlan {
    let Some(keychain) = keychain else {
        return ClassicCleanupPlan {
            keychain_deletes: Vec::new(),
            defaults_deletes: Vec::new(),
            kept: 0,
            mark_done: false,
        };
    };
    let mut kept: u32 = 0;
    let mut keychain_deletes: Vec<KeychainDelete> = Vec::new();
    for item in keychain {
        match classic_keychain_delete(&bundle_id, &item) {
            Some(delete) => keychain_deletes.push(delete),
            None => kept = kept.saturating_add(1),
        }
    }
    keychain_deletes.sort();
    keychain_deletes.dedup();
    // One delete without an account covers every item of its service.
    let whole_services: Vec<String> =
        keychain_deletes.iter().filter(|d| d.account.is_none()).map(|d| d.service.clone()).collect();
    keychain_deletes.retain(|d| d.account.is_none() || !whole_services.contains(&d.service));

    let mut defaults_deletes: Vec<String> = Vec::new();
    for key in defaults_keys {
        if is_classic_defaults_key(&key) {
            defaults_deletes.push(key);
        } else {
            kept = kept.saturating_add(1);
        }
    }
    defaults_deletes.sort();
    defaults_deletes.dedup();
    ClassicCleanupPlan { keychain_deletes, defaults_deletes, kept, mark_done: true }
}

/// The delete for one item, or `None` to leave it.
fn classic_keychain_delete(bundle_id: &str, item: &KeychainLeftover) -> Option<KeychainDelete> {
    let account = item.account.clone().filter(|a| !a.is_empty());
    match item.service.as_deref() {
        // The Stack SDK's own store (vendor/stack-auth-swift-sdk-prerelease) sets no
        // service: only its two token accounts are classic's; never a bare
        // empty-service delete, which would match every item without a service.
        None | Some("") => {
            let account = account?;
            let stack_token =
                account.starts_with("stack-auth-access-") || account.starts_with("stack-auth-refresh-");
            stack_token.then(|| KeychainDelete { service: String::new(), account: Some(account) })
        }
        Some(service) => {
            if is_next_keychain_service(bundle_id, service)
                || !is_classic_keychain_service(bundle_id, service)
            {
                return None;
            }
            Some(KeychainDelete { service: service.to_owned(), account })
        }
    }
}

/// Services cmux-next-ios writes (CmuxMobileKit, CmuxAuthRuntime as NEXT builds it).
fn is_next_keychain_service(bundle_id: &str, service: &str) -> bool {
    let own = [format!("{bundle_id}.auth"), format!("{bundle_id}.phone-keys")];
    own.iter().any(|s| s == service)
        || service.starts_with("dev.cmux.mobile")
        || service.starts_with("dev.cmux.cnx.")
}

/// Services the classic app writes (ios/, Packages/iOS, Packages/Shared on main).
fn is_classic_keychain_service(bundle_id: &str, service: &str) -> bool {
    // Stack tokens (`com.cmuxterm.app.auth.<bundle id>`), device registry ids,
    // the Cloud WireGuard identity and system VPN configs, the iroh endpoint
    // identity, relay credentials and policies, the irx JSON cache.
    if service.starts_with("com.cmuxterm.") {
        return true;
    }
    // The end-to-end push key (`ai.manaflow.cmux.phone-push.<bundle id>`) and the
    // push state shared with its notification service extension.
    if service.starts_with("ai.manaflow.cmux.") {
        return true;
    }
    // The iroh v2 installation id and endpoint keys.
    if service.starts_with(&format!("{bundle_id}.cmux-iroh-")) {
        return true;
    }
    // SSH keys made in the classic terminal.
    service == "dev.cmux.ssh.keys"
}

/// Keys cmux-next-ios owns: never removed. Besides `cmuxMobile.` and `cnx.`, NEXT
/// keeps settings under `cmux.`, its own and those of the shared packages it links
/// (CmuxMobileKit/Package.swift): chat display (`cmux.chat.display.v1`), Chief
/// colors and text size (`cmux.chief.chatColors.v1`, `cmux.chief.textZoom.v1`),
/// screen sharing (`cmux.screenSharing.defaults`, `cmux.screenSharing.scope`),
/// CmuxConversation's drafts, text size and auto-translate choices
/// (`cmux.conversation.draft.*`, `cmux.conversation.textFontSize`,
/// `cmux.conversation.autoTranslate.<conversation>`) and CmuxMobileSupport's
/// keyboard dock switch. These win over every classic rule.
fn is_next_defaults_key(key: &str) -> bool {
    const NEXT_NAMESPACES: [&str; 6] =
        ["cmuxMobile.", "cnx.", "cmux.chat.", "cmux.chief.", "cmux.screenSharing.", "cmux.conversation."];
    const NEXT_KEYS: [&str; 1] = ["cmux.mobile.debug.forceRebuildKeyboardDock.v1"];
    NEXT_KEYS.contains(&key) || NEXT_NAMESPACES.iter().any(|p| key.starts_with(p))
}

/// Settings namespaces only the classic app writes (ios/, Packages/iOS and
/// Packages/Shared on main). Each is one classic subsystem that NEXT keeps no
/// settings in; several hold per-Mac, per-account or per-team keys, so they are
/// matched as a namespace. Never the whole `cmux.` prefix: NEXT keeps settings
/// there too (see `is_next_defaults_key`).
const CLASSIC_DEFAULTS_NAMESPACES: [&str; 12] = [
    // Task composer, templates, feed, terminal and debug settings, remote flags,
    // paired-Mac backup and recovery, workspace snapshots, haptics, scrollback.
    "cmux.mobile.",
    // Push opt-in, device token, registered account, pending unregisters.
    "cmux.notifications.",
    // Device registry id and its witness.
    "cmux.deviceRegistry.",
    // iroh config, path preference, identity, broker credentials, app instance.
    "cmux.iroh.",
    // Terminal toolbar, accessory bar and zoom.
    "cmux.terminal.toolbar.",
    "cmux.terminal.accessory.",
    "cmux.terminal.zoom.",
    // Debug and diagnostics switches.
    "cmux.debug.",
    "cmux.diagnostics.",
    // Cloud device identity.
    "cmux.cloud.",
    // The paired-Mac backup's legacy migration markers.
    "cmux.pairedMacBackup.",
    // Failed push replies kept for retry.
    "cmux.push.reply.failure.",
];

/// Exact classic settings keys.
const CLASSIC_DEFAULTS_KEYS: [&str; 13] = [
    // Auth.
    "auth_stack_project_id",
    "auth_has_tokens",
    "auth_cached_user",
    "auth_selected_team",
    "AuthEnvironment",
    "selected_team",
    "has_tokens",
    "cached_user",
    // Presence and telemetry.
    "presenceServiceURL",
    "sendAnonymousTelemetry",
    // Mac selection, simulator stream quality, the Keychain migration marker.
    "cmux.workspaces.macSelection",
    "cmux.simulatorStream.quality",
    "cmux.v2.keychain.migration-complete",
];

/// UserDefaults keys the classic app writes: a named classic key, or a key in a
/// named classic namespace; never one of NEXT's.
fn is_classic_defaults_key(key: &str) -> bool {
    if is_next_defaults_key(key) {
        return false;
    }
    CLASSIC_DEFAULTS_KEYS.contains(&key) || CLASSIC_DEFAULTS_NAMESPACES.iter().any(|p| key.starts_with(p))
}

#[cfg(test)]
#[path = "classic_leftovers_tests.rs"]
mod tests;
