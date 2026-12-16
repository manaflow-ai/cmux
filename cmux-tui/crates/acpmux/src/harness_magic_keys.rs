//! Harness magic's switch names (RFD 0158): a feature's settings key and its kill-switch environment
//! variable. In base so code below the hub (the Claude translator's `continue`) names them without
//! reaching up; `hub/harness_magic.rs` keeps the registry and re-exports these (RFD 0280).
//! The shared gate ([`enabled`]) is here too, for the same reason.

use serde_json::Value;

/// The settings key of `feature`'s off switch.
pub(crate) fn setting_key(feature: &str) -> String {
    format!("agents.harnessMagic.{feature}.enabled")
}

/// The environment variable of `feature`'s kill switch: `ACPMUX_HM_` and the name upper-cased,
/// every character that is not a letter or digit `_` (`prefetch-files` is
/// `ACPMUX_HM_PREFETCH_FILES`).
pub(crate) fn env_key(feature: &str) -> String {
    let name: String = feature
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_uppercase() } else { '_' })
        .collect();
    format!("ACPMUX_HM_{name}")
}

/// The harness magic feature `hub/sidecars.rs` gates (off by default).
pub(crate) const SIDECARS_FEATURE: &str = "sidecars";

/// The features the shared gate reads off unless their setting is `true` (opinionated nudges).
pub(crate) const DEFAULT_OFF: &[&str] = &[SIDECARS_FEATURE];

/// Whether `feature` is on, given the settings file (`doc`, `None` when missing or unreadable)
/// and an environment lookup: on unless its setting is `false` or its kill switch is `0`,
/// `false` or `off`; a [`DEFAULT_OFF`] feature is off unless its setting is `true`.
pub(crate) fn enabled_in(
    feature: &str,
    doc: Option<&Value>,
    env: &dyn Fn(&str) -> Option<String>,
) -> bool {
    if let Some(v) = env(&env_key(feature)) {
        let v = v.trim().to_ascii_lowercase();
        if matches!(v.as_str(), "0" | "false" | "off" | "no") {
            return false;
        }
    }
    doc.and_then(|d| crate::user_settings::value(d, &setting_key(feature)))
        .and_then(|v| v.as_bool())
        .unwrap_or(!DEFAULT_OFF.contains(&feature))
}

/// Whether `feature` is on now (the settings file read at each call, as every daemon setting is).
pub(crate) fn enabled(feature: &str) -> bool {
    let doc = match crate::user_settings::read() {
        crate::user_settings::Settings::Parsed(doc) => Some(doc),
        _ => None,
    };
    enabled_in(feature, doc.as_ref(), &|k| std::env::var(k).ok())
}
