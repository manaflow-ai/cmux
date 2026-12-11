//! Harness magic's switch names (RFD 0158): a feature's settings key and its kill-switch environment
//! variable. In base so code below the hub (the Claude translator's `continue`) names them without
//! reaching up; `hub/harness_magic.rs` keeps the registry and re-exports these (RFD 0280).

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
