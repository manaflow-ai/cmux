//! Invite-wave flags (plans/cmux-next/tui-tester-rollout.md #10).
//!
//! The nightly publishes `notes/flags.json` beside the release notes, signed
//! (`notes/flags.json.sig`, base64 Ed25519) with the same `content-signing`
//! key, from the reviewed `release-notes/next/flags.json`:
//!
//! ```json
//! { "version": 1,
//!   "default": { "DisabledFeatures": ["cloud-vm"] },
//!   "cohorts": { "linux-wave-1": { "DisabledFeatures": ["remote-browser"] } } }
//! ```
//!
//! Each object holds policy keys in the shape of `managed/policy.rs`; a
//! cohort's keys replace the default's. The owner fetches the document at
//! start (`owner_start/background_checks.rs`) and caches it at the state root
//! only when the signature verifies; every reader verifies the cache again,
//! so an edited file on disk counts for nothing. A tester's cohort comes from
//! `CMUX_TUI_COHORT` or the `tester.cohort` key of cmux.json, else `default`.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use base64::Engine;
use serde_json::Value;

/// The `content-signing` public key (raw, base64), as `ContentSignature.publicKey` in the app.
const PUBLIC_KEY: &str = "AnrDI4vqN4lFGX2IpzeWPZsa/Hk7yQMkVIKppFwAst4=";
/// Where the nightly publishes the document.
pub(crate) const FLAGS_URL: &str = "https://files-next.cmux.com/nightly-next/next/notes/flags.json";
/// Where the nightly publishes the hybrid `cmux-signed-envelope` sibling.
pub(crate) const FLAGS_ENVELOPE_URL: &str =
    "https://files-next.cmux.com/nightly-next/next/notes/flags.envelope.json";
pub(crate) const ENVELOPE_PURPOSE: &str = "cmux-feature-flags";
const CACHE_NAME: &str = "flags.json";
const ENVELOPE_CACHE_NAME: &str = "flags.envelope.json";
const UPGRADE_RATCHET_NAME: &str = "flags-envelope-ratchet.json";
const PQ_RATCHET_NAME: &str = "pq-ratchet.json";
const UPGRADE_SCOPE: &str = "feature-flags";
const DEFAULT_COHORT: &str = "default";
#[cfg(debug_assertions)]
pub(crate) const TEST_URL_ENV: &str = "CMUX_TUI_TEST_FLAGS_URL";
#[cfg(debug_assertions)]
const TEST_PUBLIC_KEY_ENV: &str = "CMUX_TUI_TEST_CONTENT_PUBLIC_KEY";

/// Maximum size accepted for a flags document.
pub(crate) const MAX_FLAGS_BYTES: usize = 256 * 1024;
const MAX_SIG_BYTES: usize = 1024;
const ED25519_SIG_LEN: usize = 64;
const ED25519_KEY_LEN: usize = 32;

/// Whether `signature` (canonical base64 text, 64 bytes) is an Ed25519 signature of `data` by
/// `public_key` (canonical raw base64, 32 bytes).
pub(crate) fn verify(data: &[u8], signature: &[u8], public_key: &str) -> bool {
    if signature.len() > MAX_SIG_BYTES {
        return false;
    }
    let engine = &base64::engine::general_purpose::STANDARD;
    let Ok(sig_text) = std::str::from_utf8(signature) else {
        return false;
    };
    let sig_trimmed = sig_text.trim();
    let Ok(signature) = engine.decode(sig_trimmed) else {
        return false;
    };
    if signature.len() != ED25519_SIG_LEN || engine.encode(&signature) != sig_trimmed {
        return false;
    }
    let Ok(key) = engine.decode(public_key) else { return false };
    if key.len() != ED25519_KEY_LEN || engine.encode(&key) != public_key {
        return false;
    }
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, key)
        .verify(data, &signature)
        .is_ok()
}

/// The policy keys `document` sets for `cohort`: the default's, replaced by the cohort's.
/// None when the document is not version 1.
pub(crate) fn resolve(document: &Value, cohort: &str) -> Option<BTreeMap<String, Value>> {
    if document.get("version").and_then(Value::as_u64) != Some(1) {
        return None;
    }
    let mut keys = BTreeMap::new();
    let objects =
        [document.get("default"), document.get("cohorts").and_then(|cohorts| cohorts.get(cohort))];
    for object in objects.into_iter().flatten().filter_map(Value::as_object) {
        keys.extend(object.iter().map(|(key, value)| (key.clone(), value.clone())));
    }
    Some(keys)
}

/// `DisabledFeatures` of resolved keys.
pub(crate) fn disabled_features(keys: &BTreeMap<String, Value>) -> Vec<String> {
    keys.get("DisabledFeatures")
        .and_then(Value::as_array)
        .map(|items| items.iter().filter_map(|item| item.as_str().map(String::from)).collect())
        .unwrap_or_default()
}

/// The public key this build trusts.
pub(crate) fn public_key() -> String {
    #[cfg(debug_assertions)]
    if let Some(key) = std::env::var(TEST_PUBLIC_KEY_ENV).ok().filter(|key| !key.is_empty()) {
        return key;
    }
    PUBLIC_KEY.to_string()
}

/// The state root (`owner-panics-*.jsonl`, the caches) for this process.
pub(crate) fn state_root() -> Option<PathBuf> {
    let sessions = cmux_tui_core::platform::workspace_state_dir()?;
    Some(sessions.parent().map(PathBuf::from).unwrap_or(sessions))
}

fn cache_paths(root: &Path) -> (PathBuf, PathBuf) {
    (root.join(CACHE_NAME), root.join(format!("{CACHE_NAME}.sig")))
}

/// The sibling `flags.envelope.json` URL for `flags_url`.
pub(crate) fn envelope_url(flags_url: &str) -> String {
    if let Some(prefix) = flags_url.strip_suffix("/flags.json") {
        format!("{prefix}/flags.envelope.json")
    } else if flags_url == FLAGS_URL {
        FLAGS_ENVELOPE_URL.to_owned()
    } else {
        format!("{flags_url}.envelope.json")
    }
}

fn content_keys(public_key: &str) -> Result<Vec<cmux_signed_envelope::Key>, String> {
    let engine = &base64::engine::general_purpose::STANDARD;
    let raw = engine.decode(public_key).map_err(|_| "invalid content public key".to_owned())?;
    if raw.len() != ED25519_KEY_LEN || engine.encode(&raw) != public_key {
        return Err("invalid content public key".to_owned());
    }
    let raw: [u8; 32] = raw.try_into().map_err(|_| "invalid content public key".to_owned())?;
    Ok(vec![(cmux_signed_envelope::key_id(&raw), raw)])
}

fn open_envelope_doc(
    root: &Path,
    envelope: &[u8],
    key: &str,
    partners: &[cmux_signed_envelope::hybrid::Partner],
    now: u64,
) -> Result<Value, String> {
    if envelope.len() > MAX_FLAGS_BYTES {
        return Err(format!("flags envelope exceeds {MAX_FLAGS_BYTES} bytes"));
    }
    let keys = content_keys(key)?;
    let payload = cmux_signed_envelope::open_with_partners_and_ratchet(
        envelope,
        &keys,
        partners,
        Some(&root.join(PQ_RATCHET_NAME)),
    )?;
    if payload.len() > MAX_FLAGS_BYTES {
        return Err(format!("flags document exceeds {MAX_FLAGS_BYTES} bytes"));
    }
    let document: Value =
        serde_json::from_slice(&payload).map_err(|error| format!("not JSON: {error}"))?;
    if document.get("schema").and_then(Value::as_u64) != Some(1) {
        return Err("unknown flags envelope payload schema".into());
    }
    if document.get("purpose").and_then(Value::as_str) != Some(ENVELOPE_PURPOSE) {
        return Err("flags envelope has wrong purpose".into());
    }
    if resolve(&document, DEFAULT_COHORT).is_none() {
        return Err("not a version 1 document".into());
    }
    check_freshness(&document, now)?;
    Ok(document)
}

fn check_seq_not_rolled_back(existing: Option<&Value>, document: &Value) -> Result<(), String> {
    let next_seq = match document.get("seq") {
        None | Some(Value::Null) => None,
        Some(v) => Some(v.as_u64().ok_or_else(|| "malformed seq".to_owned())?),
    };
    if let Some(prev_seq) = existing.and_then(|doc| doc.get("seq").and_then(Value::as_u64)) {
        match next_seq {
            Some(next_seq) if next_seq >= prev_seq => {}
            Some(next_seq) => {
                return Err(format!(
                    "replayed sequence {next_seq} is older than cached {prev_seq}"
                ));
            }
            None => {
                return Err(format!("missing sequence after cached seq {prev_seq}"));
            }
        }
    }
    Ok(())
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_secs())
}

fn check_freshness(document: &Value, now: u64) -> Result<(), String> {
    let issued_at = match document.get("issued_at") {
        None | Some(Value::Null) => None,
        Some(v) => Some(v.as_u64().ok_or_else(|| "malformed issued_at".to_owned())?),
    };
    let Some(expires_at) = document.get("expires_at") else {
        return Ok(());
    };
    let Some(expires_at) = expires_at.as_u64() else {
        return Err("malformed expires_at".into());
    };
    if let Some(issued_at) = issued_at
        && expires_at < issued_at
    {
        return Err("document expires before it was issued".into());
    }
    if now > 0 && now >= expires_at {
        return Err(format!("document expired at {expires_at}"));
    }
    Ok(())
}

/// Caches a fetched hybrid signed envelope (`notes/flags.envelope.json`), arming the one-way
/// upgrade ratchet so later fetches never downgrade back to legacy detached `flags.json` + `.sig`.
pub(crate) fn store_envelope(root: &Path, envelope: &[u8], key: &str) -> Result<(), String> {
    store_envelope_with_partners_at(root, envelope, key, &[], now_secs())
}

pub(crate) fn store_envelope_with_partners_at(
    root: &Path,
    envelope: &[u8],
    key: &str,
    partners: &[cmux_signed_envelope::hybrid::Partner],
    now: u64,
) -> Result<(), String> {
    let ratchet = root.join(UPGRADE_RATCHET_NAME);
    // Validate ratchet health and read the cached seq floor BEFORE opening the candidate
    // envelope (so arming pq-ratchet.json cannot invalidate a classical-only cached seq floor).
    let _ = cmux_signed_envelope::upgrade_ratchet::is_armed(&ratchet, UPGRADE_SCOPE)?;
    let existing = cached_with_partners_at(root, key, partners, 0);
    let document = open_envelope_doc(root, envelope, key, partners, now)?;
    check_seq_not_rolled_back(existing.as_ref(), &document)?;
    cmux_signed_envelope::upgrade_ratchet::arm(&ratchet, UPGRADE_SCOPE)?;
    write_atomic(&root.join(ENVELOPE_CACHE_NAME), envelope)
}

/// Caches a fetched document when its signature verifies, it is bounded, unexpired, and does not
/// roll back an already-cached `seq`. Refused once the signed-envelope upgrade ratchet is armed.
pub(crate) fn store(root: &Path, data: &[u8], signature: &[u8], key: &str) -> Result<(), String> {
    store_at(root, data, signature, key, now_secs())
}

pub(crate) fn store_at(
    root: &Path,
    data: &[u8],
    signature: &[u8],
    key: &str,
    now: u64,
) -> Result<(), String> {
    if cmux_signed_envelope::upgrade_ratchet::is_armed(
        &root.join(UPGRADE_RATCHET_NAME),
        UPGRADE_SCOPE,
    )? {
        return Err(
            "signed flags envelope ratchet is armed; refusing legacy detached flags.json".into()
        );
    }
    if data.len() > MAX_FLAGS_BYTES {
        return Err(format!("flags document exceeds {MAX_FLAGS_BYTES} bytes"));
    }
    if !verify(data, signature, key) {
        return Err("bad signature".into());
    }
    let document: Value =
        serde_json::from_slice(data).map_err(|error| format!("not JSON: {error}"))?;
    if resolve(&document, DEFAULT_COHORT).is_none() {
        return Err("not a version 1 document".into());
    }
    check_freshness(&document, now)?;
    let existing = cached_at(root, key, 0);
    check_seq_not_rolled_back(existing.as_ref(), &document)?;
    let (data_path, signature_path) = cache_paths(root);
    // The signature first: a crash between the two leaves a pair that fails
    // verification, never an old signature that vouches for nothing new.
    write_atomic(&signature_path, signature)?;
    write_atomic(&data_path, data)
}

/// The cached document, when its signature verifies and it has not expired.
pub(crate) fn cached(root: &Path, key: &str) -> Option<Value> {
    cached_at(root, key, now_secs())
}

pub(crate) fn cached_at(root: &Path, key: &str, now: u64) -> Option<Value> {
    cached_with_partners_at(root, key, &[], now)
}

pub(crate) fn cached_with_partners_at(
    root: &Path,
    key: &str,
    partners: &[cmux_signed_envelope::hybrid::Partner],
    now: u64,
) -> Option<Value> {
    let armed = cmux_signed_envelope::upgrade_ratchet::is_armed(
        &root.join(UPGRADE_RATCHET_NAME),
        UPGRADE_SCOPE,
    )
    .ok()?;
    let env_path = root.join(ENVELOPE_CACHE_NAME);
    if let Ok(envelope) = std::fs::read(&env_path) {
        return open_envelope_doc(root, &envelope, key, partners, now).ok();
    }
    if armed {
        return None;
    }
    let (data_path, signature_path) = cache_paths(root);
    let data = std::fs::read(data_path).ok()?;
    let signature = std::fs::read(signature_path).ok()?;
    if data.len() > MAX_FLAGS_BYTES || signature.len() > MAX_SIG_BYTES {
        return None;
    }
    if !verify(&data, &signature, key) {
        return None;
    }
    let document: Value = serde_json::from_slice(&data).ok()?;
    check_freshness(&document, now).ok()?;
    Some(document)
}

/// This tester's cohort: `CMUX_TUI_COHORT`, else cmux.json `tester.cohort`, else `default`.
pub(crate) fn cohort(env: &dyn Fn(&str) -> Option<String>, settings: Option<&Value>) -> String {
    env("CMUX_TUI_COHORT")
        .filter(|value| !value.trim().is_empty())
        .or_else(|| {
            settings
                .and_then(|root| cmux_config::value::value_at(root, &["tester", "cohort"][..]))
                .and_then(Value::as_str)
                .filter(|value| !value.trim().is_empty())
                .map(String::from)
        })
        .map(|value| value.trim().to_string())
        .unwrap_or_else(|| DEFAULT_COHORT.to_string())
}

/// cmux.json as JSON, when it parses.
pub(crate) fn settings() -> Option<Value> {
    std::fs::read_to_string(cmux_config::config_path())
        .ok()
        .and_then(|text| cmux_config::jsonc::parse(&text).ok())
}

/// The cohort and what the cached, verified document turns off for it.
pub(crate) fn report() -> (String, Vec<String>) {
    let env = |name: &str| std::env::var(name).ok();
    let cohort = cohort(&env, settings().as_ref());
    let disabled = state_root()
        .and_then(|root| cached(&root, &public_key()))
        .and_then(|document| resolve(&document, &cohort))
        .map(|keys| disabled_features(&keys))
        .unwrap_or_default();
    (cohort, disabled)
}

/// The `DisabledFeatures` name of docked workspaces.
pub(crate) const DOCKED_WORKSPACES: &str = "docked-workspaces";
/// Turns docked workspaces on without editing cmux-tui.json.
pub(crate) const DOCKED_WORKSPACES_ENV: &str = "CMUX_TUI_DOCKED_WORKSPACES";

/// Whether docked workspaces (plans/cmux-next/docked-workspace-DESIGN.md) are
/// on. The prototype is off by default: cmux-tui.json
/// `viewport.docked_workspaces: true` or `CMUX_TUI_DOCKED_WORKSPACES=1` turns
/// it on, and the managed policy or this tester's wave can still turn it off.
pub(crate) fn docked_workspaces_enabled(
    configured: bool,
    env: &dyn Fn(&str) -> Option<String>,
) -> bool {
    let requested = configured
        || env(DOCKED_WORKSPACES_ENV)
            .is_some_and(|value| matches!(value.trim(), "1" | "true" | "on" | "yes"));
    requested && !disables(DOCKED_WORKSPACES)
}

/// The `DisabledFeatures` name of `cmux tmux attach`.
pub(crate) const TMUX_CONTROL_MODE: &str = "tmux-control-mode";
/// Turns `cmux tmux attach` on.
pub(crate) const TMUX_CONTROL_MODE_ENV: &str = "CMUX_TUI_TMUX_CONTROL_MODE";

/// Whether `cmux tmux attach` (plans/feat-control-mode-terminals/DESIGN.md)
/// is on. The experiment is off by default: `CMUX_TUI_TMUX_CONTROL_MODE=1`
/// turns it on, and the managed policy or this tester's wave can still turn
/// it off.
pub(crate) fn tmux_control_mode_enabled(env: &dyn Fn(&str) -> Option<String>) -> bool {
    env(TMUX_CONTROL_MODE_ENV)
        .is_some_and(|value| matches!(value.trim(), "1" | "true" | "on" | "yes"))
        && !disables(TMUX_CONTROL_MODE)
}

/// The `DisabledFeatures` name of the hybrid chat start (cmux-cloud-start-core `hybrid`): a
/// `cmux chat --on cloud` that answers here at once and moves to its Cloud machine once it is up.
pub(crate) const HYBRID_CHAT_START: &str = "hybrid-chat-start";
/// Turns the hybrid chat start on (`1`, `true`, `on`, `yes`) or off (`0`, `false`, `off`, `no`)
/// whatever the plan.
pub(crate) const HYBRID_CHAT_START_ENV: &str = "CMUX_HYBRID_START";

/// The `DisabledFeatures` name of a hybrid start that takes `--attach` files.
pub(crate) const HYBRID_ATTACH: &str = "hybrid-attach";
/// Lets a hybrid start take `--attach` (`1`, `true`, `on`, `yes`). Off by default: with it off, a
/// Cloud start with `--attach` stays the Cloud one, which refuses the files, as before.
pub(crate) const HYBRID_ATTACH_ENV: &str = "CMUX_HYBRID_ATTACH";

/// Whether a hybrid start takes `--attach`: [`HYBRID_ATTACH_ENV`] turns it on, and the managed
/// policy or this tester's wave can still turn it off (`disabled`).
pub(crate) fn hybrid_attach_enabled(
    env: &dyn Fn(&str) -> Option<String>,
    disabled: &dyn Fn(&str) -> bool,
) -> bool {
    env(HYBRID_ATTACH_ENV).is_some_and(|value| matches!(value.trim(), "1" | "true" | "on" | "yes"))
        && !disabled(HYBRID_ATTACH)
}

/// The hybrid start's flag (`hybrid::Account::flag`), which wins over the plan: `CMUX_HYBRID_START`
/// when it says on or off, else off when the managed policy or this tester's wave disables
/// [`HYBRID_CHAT_START`] (`disabled`), else on when cmux-next.json's `cloud.autoCloud` is `true`
/// (`auto_cloud`, read only then; Leo, 2026-11-24: "austin was also really wanting to have a demo
/// of the auto/hybrid cloud thing"), else none (the plan decides). A `false` or absent key is none,
/// never off: it leaves the plan's default as it was.
pub(crate) fn hybrid_chat_start_flag(
    env: &dyn Fn(&str) -> Option<String>,
    disabled: &dyn Fn(&str) -> bool,
    auto_cloud: &dyn Fn() -> Option<bool>,
) -> Option<bool> {
    match env(HYBRID_CHAT_START_ENV).as_deref().map(str::trim) {
        Some("1" | "true" | "on" | "yes") => Some(true),
        Some("0" | "false" | "off" | "no") => Some(false),
        _ if disabled(HYBRID_CHAT_START) => Some(false),
        _ if auto_cloud() == Some(true) => Some(true),
        _ => None,
    }
}

/// Whether the managed policy or this tester's wave turns `feature` off.
pub(crate) fn disables(feature: &str) -> bool {
    let env = |name: &str| std::env::var(name).ok();
    let managed = cmux_config::managed::default_reader(env).read();
    let managed_off = managed
        .forced
        .get("DisabledFeatures")
        .and_then(Value::as_array)
        .is_some_and(|items| items.iter().any(|item| item.as_str() == Some(feature)));
    managed_off || report().1.iter().any(|item| item == feature)
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    use std::io::Write;
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let mut temp = tempfile::NamedTempFile::new_in(dir)
        .map_err(|error| format!("write {}: {error}", path.display()))?;
    temp.write_all(bytes).map_err(|error| format!("write {}: {error}", path.display()))?;
    temp.as_file().sync_all().map_err(|error| format!("sync {}: {error}", path.display()))?;
    temp.persist(path)
        .map(|_| ())
        .map_err(|error| format!("write {}: {}", path.display(), error.error))
}

#[cfg(test)]
#[path = "feature_flags_tests.rs"]
mod tests;
