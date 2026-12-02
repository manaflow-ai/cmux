//! The consent helpers the share host calls (moved from acpmux's `cli::cloud_join`): the consent
//! status the gates read, the refusal record the app's sheet asks from, and the grant a control
//! approval writes.

use crate::machine_record::{SIGNED_IN_MACHINES, authority, consent_status, machine_user_id};
use anyhow::Result;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};

/// Grants "control for my other signed-in machines" for `account`, the account a control
/// approval was admitted for (`approval.rs`). It holds only for the account this machine is
/// joined as, so an approval for any other account, or a machine with no join, grants nothing.
pub(crate) fn grant_signed_in_machines_for(account: &str) -> std::result::Result<(), String> {
    match machine_user_id().as_deref() {
        None => Err("this Mac is not joined to an account".into()),
        Some(joined) if joined != account => {
            Err("this Mac is joined as another account than the one that allowed it".into())
        }
        Some(joined) => authority()
            .and_then(|authority| {
                authority.set_as(SIGNED_IN_MACHINES, true, Some(joined.to_owned()))
            })
            .map(|_| ())
            .map_err(|e| e.to_string()),
    }
}

/// This machine's consent and the account it is joined as, read now (blocking file reads).
pub fn signed_in_machines_granted_here() -> (bool, Option<String>) {
    let account = machine_user_id();
    let granted = crate::machine_record::signed_in_machines_granted(
        &consent_status_for(&json!({})),
        account.as_deref(),
    );
    (granted, account)
}

/// The consent status the gates read, as it holds for the account this machine is joined as.
pub(crate) fn consent_status_for(_params: &Value) -> Value {
    let status =
        authority().map(|authority| authority.status()).unwrap_or_else(|_| consent_status());
    crate::machine_consent::for_account(status, machine_user_id().as_deref())
}

/// Records that `surface` was refused, so the app's sheet asks the person for it.
pub(crate) fn record_consent_refusal(surface: &str) -> Result<()> {
    let user = (surface == SIGNED_IN_MACHINES).then(machine_user_id).flatten();
    authority()?.refused_by(surface, None, user.as_deref())
}

/// `<account_home>/.acpmux`, or the real directory it links to when it is a symlink to the
/// person's own supervised home (`<account_home>/.acpmux-supervised/<name>`).
pub(crate) fn resolve_supervised_home(account_home: &Path) -> PathBuf {
    let link = default_home_in(account_home);
    let is_link = |p: &Path| std::fs::symlink_metadata(p).is_ok_and(|m| m.file_type().is_symlink());
    if !is_link(&link) {
        return link;
    }
    let supervised = account_home.join(".acpmux-supervised");
    if is_link(&supervised) {
        return link;
    }
    let (Ok(real), Ok(account)) =
        (std::fs::canonicalize(&link), std::fs::canonicalize(account_home))
    else {
        return link;
    };
    if real.parent() == Some(account.join(".acpmux-supervised").as_path()) && real.is_dir() {
        real
    } else {
        link
    }
}

/// The default node home for the OS account whose home folder is `account_home`.
pub(crate) fn default_home_in(account_home: &Path) -> PathBuf {
    account_home.join(".acpmux")
}
