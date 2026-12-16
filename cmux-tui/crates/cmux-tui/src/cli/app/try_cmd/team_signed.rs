//! Signed hybrid `cmux-signed-envelope` verification and persistent one-way upgrade ratchet for
//! `tree/<key>/team-signed/completion.signed.json` (`scripts/ci/cmux_tui_team_sign.py`).

use std::path::Path;

use cmux_host::updater::channel;
use serde_json::Value;

use super::live::{
    LIVE_MAX_BYTES, LivePayload, Store, Wanted, get_small, team_signed, team_signed_url, tree_key,
};

/// Payload `purpose` for `team-signed/completion.signed.json` (`scripts/ci/cmux_tui_team_sign.py`).
pub(super) const TEAM_SIGNED_PURPOSE: &str = "cmux-team-signed-set";
const TEAM_SIGNED_UPGRADE_RATCHET: &str = "team-signed-ratchet.json";
const TEAM_SIGNED_PQ_RATCHET: &str = "pq-ratchet.json";
const TEAM_SIGNED_RATCHET_SCOPE: &str = "team-signed";

/// `cmux-tui/tree/<key>/team-signed/completion.signed.json`: the hybrid `cmux-signed-envelope`
/// wrapping `completion.json`.
pub(super) fn team_signed_signed_url(base: &str, tree_key: &str) -> String {
    format!("{base}tree/{tree_key}/team-signed/completion.signed.json")
}

/// Opens and checks a hybrid `cmux-signed-envelope` wrapping `team-signed/completion.json`
/// for `expected_tree_key`.
pub(super) fn parse_team_signed_envelope(
    body: &[u8],
    expected_tree_key: &str,
    keys: &[(String, [u8; 32])],
    partners: &[cmux_signed_envelope::hybrid::Partner],
    pq_ratchet: Option<&Path>,
) -> Result<Value, String> {
    let payload =
        cmux_signed_envelope::open_with_partners_and_ratchet(body, keys, partners, pq_ratchet)?;
    let completion: Value = serde_json::from_slice(&payload)
        .map_err(|error| format!("the signed Team-signed set payload does not parse: {error}"))?;
    if completion.get("schema").and_then(Value::as_u64) != Some(1) {
        return Err(format!(
            "the signed Team-signed set has unknown schema {:?}",
            completion.get("schema")
        ));
    }
    if completion.get("purpose").and_then(Value::as_str) != Some(TEAM_SIGNED_PURPOSE) {
        return Err(format!(
            "the signed Team-signed set has wrong purpose {:?}",
            completion.get("purpose")
        ));
    }
    if completion.get("key").and_then(Value::as_str) != Some(expected_tree_key) {
        return Err(format!(
            "the signed Team-signed set is for tree {:?}, not {expected_tree_key}",
            completion.get("key")
        ));
    }
    if !completion.get("files").is_some_and(Value::is_object) {
        return Err("the signed Team-signed set has no files object".to_owned());
    }
    Ok(completion)
}

/// Fetches the Team-signed completion manifest for `tree_key`, preferring `completion.signed.json`
/// (arming a persistent one-way upgrade ratchet and PQ ratchet on first verified envelope) and
/// falling back to unsigned `completion.json` only on 404 before the ratchet arms.
pub(super) fn fetch_team_signed_completion(
    base: &str,
    tree_key: &str,
    state_root: &Path,
    keys: &[(String, [u8; 32])],
    partners: &[cmux_signed_envelope::hybrid::Partner],
) -> Result<Option<Value>, String> {
    let ratchet = state_root.join(TEAM_SIGNED_UPGRADE_RATCHET);
    let armed =
        cmux_signed_envelope::upgrade_ratchet::is_armed(&ratchet, TEAM_SIGNED_RATCHET_SCOPE)?;
    if let Some(envelope) = get_small(&team_signed_signed_url(base, tree_key), LIVE_MAX_BYTES)? {
        let pq_ratchet = state_root.join(TEAM_SIGNED_PQ_RATCHET);
        let completion =
            parse_team_signed_envelope(&envelope, tree_key, keys, partners, Some(&pq_ratchet))?;
        cmux_signed_envelope::upgrade_ratchet::arm(&ratchet, TEAM_SIGNED_RATCHET_SCOPE)?;
        return Ok(Some(completion));
    }
    if armed {
        return Err(format!(
            "tree {tree_key}: signed Team-signed completion ratchet is armed; refusing unsigned completion.json"
        ));
    }
    let Some(body) = get_small(&team_signed_url(base, tree_key), LIVE_MAX_BYTES)? else {
        return Ok(None);
    };
    let completion: Value = serde_json::from_slice(&body)
        .map_err(|error| format!("the Team-signed set of tree {tree_key}: {error}"))?;
    Ok(Some(completion))
}

/// Resolves `files` against `payload`'s Team-signed set (verifying `completion.signed.json` when
/// served or once the upgrade ratchet is armed).
pub(super) fn team_files_from_live(
    files: Vec<Wanted>,
    payload: &LivePayload,
    base: &str,
    store: &Store,
) -> Result<Vec<Wanted>, String> {
    let key = tree_key(payload.tree_key.as_deref()).ok_or(
        "this Team-signed app takes only a Team-signed build, and the live file names no tree",
    )?;
    let completion = fetch_team_signed_completion(
        base,
        key,
        &store.root,
        &channel::trusted_keys(),
        &[],
    )?
    .ok_or_else(|| {
        format!(
            "tree {key} has no Team-signed set yet, and this Team-signed app runs no ad-hoc \
                     binary (only merged feat-cmux-next commits are Team-signed, by \
                     cmux-tui-team-signed.yml)"
        )
    })?;
    team_signed(files, key, &completion, base)
}

#[cfg(test)]
#[path = "team_signed_tests.rs"]
mod tests;
