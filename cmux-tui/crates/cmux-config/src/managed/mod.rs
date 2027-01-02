//! Values an administrator set for cmux (Swift `ManagedPreferences`). Keys
//! that start with a lowercase letter are cmux.json key paths
//! (`appearance.borders`); keys that start with an uppercase letter are
//! policy keys that are not user settings (`EnrollmentToken`, ...). Forced
//! values override the user's file; recommended values only replace the
//! product default. Any local user can write non-forced values, so policy
//! keys are read from forced values only.

#[cfg(all(target_os = "macos", feature = "managed-read"))]
mod cf;
#[cfg(feature = "full")]
pub mod chrome;
#[cfg(feature = "managed-read")]
pub mod classic;
#[cfg(feature = "managed-read")]
pub mod credentials;
#[cfg(any(feature = "managed-read", feature = "full"))]
pub mod features;
#[cfg(feature = "full")]
pub mod manifest;
#[cfg(feature = "schema")]
mod policy;
#[cfg(feature = "managed-read")]
mod reader;
#[cfg(feature = "full")]
pub mod status;
#[cfg(feature = "schema")]
mod team;

#[cfg(any(feature = "schema", feature = "managed-read", feature = "full"))]
use std::collections::BTreeMap;

#[cfg(feature = "full")]
use base64::Engine as _;
#[cfg(any(feature = "schema", feature = "managed-read", feature = "full"))]
use serde_json::Value;
#[cfg(any(feature = "schema", feature = "full"))]
use serde_json::json;
#[cfg(feature = "full")]
use sha2::{Digest, Sha256};

#[cfg(all(target_os = "macos", feature = "managed-read"))]
pub use cf::CfManagedReader;
#[cfg(feature = "schema")]
pub use policy::{POLICY_KEYS, Policy, PolicyKey, PolicyType, SECRET_POLICY_KEYS};
#[cfg(feature = "full")]
pub use reader::default_reader;
#[cfg(feature = "managed-read")]
pub use reader::{
    FixedManagedReader, JsonFileManagedReader, ManagedReader, PlistFileManagedReader,
    json_from_plist, read_keys,
};
#[cfg(feature = "schema")]
pub use team::{TeamPolicyLayer, feature_value as team_feature_value};

/// The managed preference domain every channel reads.
#[cfg(feature = "managed-read")]
pub const DOMAIN: &str = "com.manaflow.cmux";
/// Classic cmux's domain: only the forced keys of [`classic`] are read.
#[cfg(feature = "managed-read")]
pub const LEGACY_DOMAIN: &str = "com.cmuxterm.app";
/// Debug builds read this file instead of the platform source.
#[cfg(feature = "managed-read")]
pub const FILE_OVERRIDE_KEY: &str = "CMUX_NEXT_MANAGED_PREFS_FILE";
/// The managed file on Linux: forced keys at the top level, recommended
/// keys under `Recommended`.
#[cfg(feature = "managed-read")]
pub const LINUX_MANAGED_FILE: &str = "/etc/cmux/managed.json";

#[cfg(any(feature = "schema", feature = "managed-read", feature = "full"))]
pub(crate) const PERSONAL_GITHUB_LOGIN: &str = "cloud.useMyGitHubLogin";

/// Expose the forced profile policy on the corresponding Settings row, including its device lock.
/// A recommended value for this policy key carries no authority.
pub(crate) fn forced_settings(mut layer: BTreeMap<String, Value>) -> BTreeMap<String, Value> {
    if let Some(value) = layer.get("HelpersAllowedSources")
        && matches!(value.as_str(), Some("any" | "developerID"))
    {
        layer.insert("helpers.allowedSources".into(), value.clone());
    }
    layer
}

/// A credential-sharing opt-in can originate only in the user's file.
#[cfg(any(feature = "schema", feature = "managed-read", feature = "full"))]
pub(crate) fn allows_non_personal_value(key: &str, value: &Value) -> bool {
    key != PERSONAL_GITHUB_LOGIN || value.as_bool() == Some(false)
}

/// Administrators may disable personal credential sharing. Only the person's file can opt in.
/// Also recognize the object form accepted by the generic Rust merge.
#[cfg(feature = "schema")]
pub(crate) fn limit_github_login_policy(
    mut layer: BTreeMap<String, Value>,
) -> BTreeMap<String, Value> {
    let nested = layer
        .get_mut("cloud")
        .and_then(Value::as_object_mut)
        .and_then(|cloud| cloud.remove("useMyGitHubLogin"));
    if nested.is_some()
        && layer.get("cloud").and_then(Value::as_object).is_some_and(|o| o.is_empty())
    {
        layer.remove("cloud");
    }
    if nested.as_ref().and_then(Value::as_bool) == Some(false) {
        layer.insert(PERSONAL_GITHUB_LOGIN.to_owned(), Value::Bool(false));
    } else if layer
        .get(PERSONAL_GITHUB_LOGIN)
        .is_some_and(|v| !allows_non_personal_value(PERSONAL_GITHUB_LOGIN, v))
    {
        layer.remove(PERSONAL_GITHUB_LOGIN);
    }
    layer
}

/// The value an administrator set for one settings key, applied over
/// `file` (the value in the person's settings file) as the settings owner
/// applies it: a forced value wins, a recommended one replaces only a
/// missing value. For launch paths that read the file directly.
#[cfg(feature = "managed-read")]
pub fn applied_to(key: &str, file: Option<Value>) -> Option<Value> {
    let mut values = read_keys(&[key], |name| std::env::var(name).ok());
    let allowed = |value: &Value| allows_non_personal_value(key, value);
    values
        .forced
        .remove(key)
        .filter(allowed)
        .or(file)
        .or_else(|| values.recommended.remove(key).filter(allowed))
}

/// Whether an administrator forces the lock `key` (`DisableFileTransfer`) in cmux's domain or
/// classic's, read now, so a profile installed meanwhile holds from the next call. Only `true`
/// locks, as in classic.
#[cfg(feature = "managed-read")]
pub fn locked(key: &str) -> bool {
    read_keys(&[key], |name| std::env::var(name).ok()).forced.get(key) == Some(&Value::Bool(true))
}

/// Whether an administrator turns `feature` off with `DisabledFeatures`, read now. A value that
/// cannot be read turns every feature off ([`features::disabled_features`]).
#[cfg(feature = "managed-read")]
pub fn feature_off(feature: &str) -> bool {
    let values = read_keys(&["DisabledFeatures"], |name| std::env::var(name).ok());
    features::disabled_features(values.forced.get("DisabledFeatures")).0.contains(&feature)
}

/// Who manages a settings key: the device's MDM profile, or the policy of
/// the device's managing team (named).
#[cfg(any(feature = "schema", feature = "full"))]
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ManagedSource {
    Device,
    Team(String),
}

#[cfg(any(feature = "schema", feature = "full"))]
impl ManagedSource {
    /// `mdm` or `team` (the status report's names).
    pub fn wire_name(&self) -> &'static str {
        match self {
            ManagedSource::Device => "mdm",
            ManagedSource::Team(_) => "team",
        }
    }

    pub fn team_name(&self) -> Option<&str> {
        match self {
            ManagedSource::Device => None,
            ManagedSource::Team(name) => Some(name),
        }
    }

    /// Swift `SettingManaged.description`.
    pub fn reason(&self, key: &str) -> String {
        match self {
            ManagedSource::Device => format!("{key} is managed by your organization"),
            ManagedSource::Team(name) if name.is_empty() => {
                format!("{key} is managed by your team")
            }
            ManagedSource::Team(name) => format!("{key} is managed by {name}"),
        }
    }

    /// `{source, team, reason}` for list rows and snapshots.
    pub fn to_json(&self, key: &str) -> Value {
        json!({"source": self.wire_name(), "team": self.team_name(), "reason": self.reason(key)})
    }
}

/// Forced and recommended managed values, keyed as written in the profile.
#[cfg(any(feature = "schema", feature = "managed-read", feature = "full"))]
#[derive(Debug, Clone, Default, PartialEq)]
pub struct ManagedPreferences {
    pub forced: BTreeMap<String, Value>,
    pub recommended: BTreeMap<String, Value>,
}

#[cfg(any(feature = "schema", feature = "managed-read", feature = "full"))]
impl ManagedPreferences {
    pub fn is_empty(&self) -> bool {
        self.forced.is_empty() && self.recommended.is_empty()
    }

    /// The forced `EnrollmentToken`, trimmed; `None` when absent or empty.
    pub fn enrollment_token(&self) -> Option<String> {
        let token = self.forced.get("EnrollmentToken")?.as_str()?.trim();
        (!token.is_empty()).then(|| token.to_string())
    }
}

/// Whether `key` names a cmux.json setting (as opposed to a policy key).
#[cfg(feature = "schema")]
pub fn is_setting_key(key: &str) -> bool {
    key.chars().next().is_some_and(char::is_lowercase)
}

/// What `team.device.enroll` takes for the MDM `EnrollmentToken`:
/// base64url(SHA-256(token)) without padding.
#[cfg(feature = "full")]
pub fn enrollment_token_hash(token: &str) -> String {
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(Sha256::digest(token.as_bytes()))
}

/// Every key the published schema lists: the settings catalog plus the
/// policy keys (the only keys the macOS reader honors).
#[cfg(feature = "full")]
pub fn published_keys(schema: &crate::schema::Schema) -> Vec<String> {
    schema
        .rows
        .iter()
        .map(|row| row.key.clone())
        .chain(POLICY_KEYS.iter().map(|key| key.name.to_string()))
        .collect()
}
