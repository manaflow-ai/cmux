//! Runtime policy for multi-Chief creation (`home.multipleChiefs` in Debug Settings).
//!
//! Off by default: people have one Chief (`agent_mux`) and Chiefs cannot create new
//! Chiefs. DEV and NIGHTLY app builds pass `CMUX_NEXT_DEBUG_TUNABLES_FILE` to the
//! Chief owner daemon; flipping `home.multipleChiefs` on in Debug Settings writes
//! that file and takes effect on the next call without restarting the daemon.
//! Release and RC builds never set that variable, so single-Chief stays enforced there.

use std::path::Path;

use serde_json::{Value, json};

use crate::chief_registry::{self, ChiefRecord, DEFAULT_CHIEF};
use crate::resource::{ResourceError, ResourceOperation};

/// Env variable naming this build's Debug Settings override file (`DebugSettingsService`).
pub const DEBUG_TUNABLES_FILE_ENV: &str = "CMUX_NEXT_DEBUG_TUNABLES_FILE";
/// Debug Settings key (`HomeTunables.multipleChiefs`).
pub const MULTIPLE_CHIEFS_KEY: &str = "home.multipleChiefs";
/// Error reason returned when multi-Chief creation is disabled.
pub const DISABLED_REASON: &str = "multiple_chiefs_disabled";
/// Human-readable refusal message.
pub const DISABLED_MESSAGE: &str = "Only one Chief is supported right now. Enable Multiple Chiefs in Debug Settings to create another.";

#[cfg(test)]
thread_local! {
    static TEST_OVERRIDE: std::cell::Cell<Option<bool>> = const { std::cell::Cell::new(None) };
}

/// Overrides [`multiple_chiefs_enabled`] for the current test thread.
#[cfg(test)]
pub(crate) struct TestMultipleChiefsGuard(Option<bool>);

#[cfg(test)]
impl TestMultipleChiefsGuard {
    pub(crate) fn enable() -> Self {
        Self::set(Some(true))
    }

    pub(crate) fn disable() -> Self {
        Self::set(Some(false))
    }

    fn set(next: Option<bool>) -> Self {
        let previous = TEST_OVERRIDE.with(|slot| {
            let prev = slot.get();
            slot.set(next);
            prev
        });
        Self(previous)
    }
}

#[cfg(test)]
impl Drop for TestMultipleChiefsGuard {
    fn drop(&mut self) {
        let previous = self.0;
        TEST_OVERRIDE.with(|slot| slot.set(previous));
    }
}

/// Whether multiple Chiefs and Chief creation are enabled for this daemon.
pub(crate) fn multiple_chiefs_enabled() -> bool {
    #[cfg(test)]
    if let Some(flag) = TEST_OVERRIDE.with(std::cell::Cell::get) {
        return flag;
    }
    multiple_chiefs_enabled_from_env()
}

fn multiple_chiefs_enabled_from_env() -> bool {
    let Some(path) = std::env::var_os(DEBUG_TUNABLES_FILE_ENV) else {
        return false;
    };
    if path.is_empty() {
        return false;
    }
    multiple_chiefs_enabled_in_file(Path::new(&path))
}

/// Reads `home.multipleChiefs` from a `debug-tunables.json` file; defaults to `false`.
pub(crate) fn multiple_chiefs_enabled_in_file(path: &Path) -> bool {
    let Ok(bytes) = std::fs::read(path) else {
        return false;
    };
    let Ok(root) = serde_json::from_slice::<Value>(&bytes) else {
        return false;
    };
    root.get("values")
        .and_then(|v| v.get(MULTIPLE_CHIEFS_KEY))
        .and_then(Value::as_bool)
        .unwrap_or(false)
}

/// Typed refusal when `chief.profile.create` or `chief.profile.adopt` is disabled.
pub(crate) fn disabled_error(operation: ResourceOperation) -> ResourceError {
    ResourceError::operation_failed(
        operation.wire_name(),
        DISABLED_REASON,
        json!({"message": DISABLED_MESSAGE, "fields": []}),
    )
}

/// Whether `record` appears in `chief.profile.list` under the active policy.
pub(crate) fn visible_in_list(record: &ChiefRecord, multiple_chiefs: bool) -> bool {
    multiple_chiefs || record.is_default || record.id == DEFAULT_CHIEF
}

/// Wire representation of `record` under the active policy: when multiple Chiefs are
/// disabled, strips the `chiefs` tool so Chief brains neither see nor invoke it.
pub(crate) fn wire(record: &ChiefRecord, multiple_chiefs: bool) -> Value {
    let mut value = chief_registry::wire(record);
    if !multiple_chiefs && let Some(tools) = value.get_mut("tools").and_then(Value::as_array_mut) {
        tools.retain(|tool| tool.as_str() != Some("chiefs"));
    }
    value
}

/// Preserves an existing `"chiefs"` grant (and strips any attempt to grant `"chiefs"`) when
/// updating a Chief's `tools` while multiple Chiefs are disabled. Without this, editing any
/// other tool on the default Chief from Settings would overwrite SQLite without `"chiefs"`.
pub(crate) fn sanitize_update_tools(
    operation: ResourceOperation,
    profile: &mut serde_json::Map<String, Value>,
    existing: Option<&ChiefRecord>,
) {
    if operation != ResourceOperation::ChiefProfileUpdate || multiple_chiefs_enabled() {
        return;
    }
    if let Some(tools) = profile.get_mut("tools").and_then(Value::as_array_mut) {
        tools.retain(|tool| tool.as_str() != Some("chiefs"));
        if existing.is_some_and(|record| record.tools.iter().any(|t| t == "chiefs")) {
            tools.push(Value::String("chiefs".to_string()));
        }
    }
}

/// Refuses `chief.profile.create` and `chief.profile.adopt` when multiple Chiefs are disabled.
pub(crate) fn check_write_allowed(operation: ResourceOperation) -> Result<(), ResourceError> {
    if matches!(
        operation,
        ResourceOperation::ChiefProfileCreate
            | ResourceOperation::ChiefProfileClone
            | ResourceOperation::ChiefProfileAdopt
    ) && !multiple_chiefs_enabled()
    {
        return Err(disabled_error(operation));
    }
    Ok(())
}

/// Wire payload for `chief.profile.list` under the active policy.
pub(crate) fn list_response(records: &[ChiefRecord], deleted: Vec<String>) -> Value {
    let multiple = multiple_chiefs_enabled();
    let chiefs: Vec<Value> = records
        .iter()
        .filter(|r| visible_in_list(r, multiple))
        .map(|r| wire(r, multiple))
        .collect();
    json!({"chiefs": chiefs, "deleted": deleted})
}

/// Wire payload for `chief.profile.get` under the active policy.
pub(crate) fn get_response(record: &ChiefRecord) -> Value {
    wire(record, multiple_chiefs_enabled())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tunables_file_defaults_to_disabled_and_tracks_live_edits() {
        let dir =
            std::env::temp_dir().join(format!("cmux-chief-policy-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("debug-tunables.json");
        let _ = std::fs::remove_file(&file);
        assert!(!multiple_chiefs_enabled_in_file(&file));

        std::fs::write(&file, r#"{"values": {}, "version": 1}"#).unwrap();
        assert!(!multiple_chiefs_enabled_in_file(&file));

        std::fs::write(&file, r#"{"values": {"home.multipleChiefs": false}, "version": 1}"#)
            .unwrap();
        assert!(!multiple_chiefs_enabled_in_file(&file));

        std::fs::write(&file, r#"{"values": {"home.multipleChiefs": true}, "version": 1}"#)
            .unwrap();
        assert!(multiple_chiefs_enabled_in_file(&file));

        std::fs::write(&file, "not json").unwrap();
        assert!(!multiple_chiefs_enabled_in_file(&file));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn sanitize_update_tools_preserves_existing_chiefs_grant_while_disabled() {
        let _guard = TestMultipleChiefsGuard::disable();
        let default_chief = ChiefRecord {
            id: DEFAULT_CHIEF.to_string(),
            display_name: "Chief".to_string(),
            role: String::new(),
            personality: String::new(),
            instructions: String::new(),
            avatar: None,
            tools: vec!["browser".to_string(), "chiefs".to_string()],
            harnesses: Vec::new(),
            engine: chief_registry::Engine::default(),
            self_edit: Vec::new(),
            locked: false,
            is_default: true,
            rev: 1,
            created_at: String::new(),
            updated_at: String::new(),
            created_by: None,
        };
        let mut profile = serde_json::Map::new();
        profile.insert("tools".to_string(), json!(["terminal"]));
        sanitize_update_tools(
            ResourceOperation::ChiefProfileUpdate,
            &mut profile,
            Some(&default_chief),
        );
        let tools: Vec<&str> =
            profile["tools"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
        assert_eq!(tools, vec!["terminal", "chiefs"]);

        let mut no_grant = default_chief;
        no_grant.tools = vec!["browser".to_string()];
        let mut grant_attempt = serde_json::Map::new();
        grant_attempt.insert("tools".to_string(), json!(["browser", "chiefs"]));
        sanitize_update_tools(
            ResourceOperation::ChiefProfileUpdate,
            &mut grant_attempt,
            Some(&no_grant),
        );
        let tools: Vec<&str> =
            grant_attempt["tools"].as_array().unwrap().iter().filter_map(Value::as_str).collect();
        assert_eq!(tools, vec!["browser"]);
    }
}
