//! A Chief's backend lives in its registry record (`harness`, `model`,
//! `effort`; Lawrence 2026-10-19, u2586: "choose the backend per Chief").
//! The brain reads its engine from `<brain home>/optchat/engine.json` at each
//! turn start (optchat-chief engine.rs), so a committed write that changes
//! the record's engine writes those three fields there. The compactor
//! stays independent. Turn speed belongs to its harness. `chief engine show` then shows the
//! record's engine.
//!
//! The brain home: the Chief home root for the default Chief (the brains
//! config's `home`, else the directory of the configured tools socket
//! `<home>/optchat/tools.sock`), `<home>/c/<last 8 of id>` for another Chief
//! (chief_brains.rs `brain_home`). A daemon that knows neither writes
//! nothing (the record still holds the engine).

use std::io::Write;
use std::path::{Path, PathBuf};

use serde_json::{Map, Value};

use crate::chief_registry::{ChiefRecord, DEFAULT_CHIEF, Engine};

/// The engine file of Chief `chief`: from the brains home when the daemon
/// runs brains, else (the default Chief only) from the tools socket's home.
pub(super) fn engine_file(
    chief: &str,
    brains_home: Option<&Path>,
    tools_socket: Option<&Path>,
) -> Option<PathBuf> {
    let home = match (chief == DEFAULT_CHIEF, brains_home) {
        (true, Some(home)) => home.to_path_buf(),
        (true, None) => tools_socket?.parent()?.parent()?.to_path_buf(),
        (false, Some(home)) => crate::chief_brains::brain_home(home, chief),
        (false, None) => return None,
    };
    Some(home.join("optchat").join("engine.json"))
}

/// `existing` (the file's JSON object, or none) with the record's engine:
/// each set field written, each unset field removed (the brain's default).
pub(super) fn merged(existing: Option<Map<String, Value>>, engine: &Engine) -> Map<String, Value> {
    let mut file = existing.unwrap_or_default();
    let previous = file.get("harness").and_then(Value::as_str);
    if crate::chief_registry::turn_harness_changed(previous, engine.harness.as_deref()) {
        file.remove("speed");
    }
    for (key, value) in
        [("harness", &engine.harness), ("model", &engine.model), ("effort", &engine.effort)]
    {
        match value {
            Some(value) => {
                file.insert(key.into(), Value::String(value.clone()));
            }
            None => {
                file.remove(key);
            }
        }
    }
    file
}

/// Writes `record`'s engine into its Chief's engine file (through a 0600
/// temporary file and a rename). Best effort: a failure is logged, the
/// record write stands.
pub(super) fn mirror(record: &ChiefRecord) {
    let brains_home = crate::chief_brains::configured_home();
    let socket = super::chief_inspect::tools_socket();
    let Some(path) = engine_file(&record.id, brains_home.as_deref(), socket.as_deref()) else {
        return;
    };
    if let Err(error) = write(&path, &record.engine) {
        eprintln!("cmux-tui: Chief {} engine to {}: {error:#}", record.id, path.display());
    }
}

// A profile may change while the supervisor is preparing the brain.
// Serialize the read, merge and publish with profile updates.
static FILE_WRITE: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[cfg(unix)]
impl ChiefRecord {
    pub(crate) fn seed_current(
        &self,
        registry: &std::sync::Mutex<Option<crate::chief_registry::ChiefStore>>,
        home: &Path,
    ) -> anyhow::Result<()> {
        // A profile reset can commit between the supervisor's original
        // lookup and launch. Like a profile edit, hold the registry lock
        // through publication, in registry -> FILE_WRITE order.
        let store = registry.lock().unwrap_or_else(|e| e.into_inner());
        let current = store
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("Chief registry closed"))?
            .get(&self.id)?
            .ok_or_else(|| anyhow::anyhow!("Chief removed before launch"))?;
        current.engine.seed_if_missing(home)
    }
}

#[cfg(unix)]
impl Engine {
    /// Profiles created before turn mirroring may already have an
    /// independent compactor. Keep any more recent turn choice intact.
    pub(crate) fn seed_if_missing(&self, home: &Path) -> anyhow::Result<()> {
        if self == &Self::default() {
            return Ok(());
        }
        write_profile(&home.join("optchat/engine.json"), self, true)
    }
}

/// The registry mirror fully replaces its turn fields on a profile edit.
pub(super) fn write(path: &Path, engine: &Engine) -> anyhow::Result<()> {
    write_profile(path, engine, false)
}

fn private_file(path: &Path) -> std::io::Result<std::fs::File> {
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    options.open(path)
}

fn write_profile(path: &Path, engine: &Engine, seed: bool) -> anyhow::Result<()> {
    use std::io::ErrorKind;
    let _guard = FILE_WRITE.lock().unwrap_or_else(|e| e.into_inner());
    let existing: Option<Map<String, Value>> = match std::fs::read(path) {
        Ok(bytes) => match serde_json::from_slice(&bytes) {
            Ok(map) => Some(map),
            Err(_) => {
                // Preserve the unreadable settings before repairing the
                // route. A failed read or backup must leave the source alone.
                let backup = path.with_extension(format!("invalid-{}.json", uuid::Uuid::new_v4()));
                let mut out = private_file(&backup)?;
                out.write_all(&bytes)?;
                out.sync_all()?;
                Some(Map::new())
            }
        },
        Err(error) if error.kind() == ErrorKind::NotFound => None,
        Err(error) => return Err(error.into()),
    };
    let create_only = seed && existing.is_none();
    let file = if seed {
        let mut file = existing.unwrap_or_default();
        // An explicit harness is a complete hot choice, including any
        // intentionally empty model or effort. Older files with no harness
        // inherited missing fields from their profile at launch.
        if file.get("harness").and_then(Value::as_str).is_some_and(|s| !s.trim().is_empty()) {
            return Ok(());
        }
        let mut changed = false;
        for (key, value) in merged(None, engine) {
            if !file.get(&key).and_then(Value::as_str).is_some_and(|s| !s.trim().is_empty()) {
                file.insert(key, value);
                changed = true;
            }
        }
        if !changed {
            return Ok(());
        }
        file
    } else {
        merged(existing, engine)
    };
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension(format!("json.{}.tmp", uuid::Uuid::new_v4()));
    let mut out = private_file(&tmp)?;
    let result = (|| -> anyhow::Result<()> {
        serde_json::to_writer_pretty(&mut out, &Value::Object(file))?;
        out.write_all(b"\n")?;
        out.sync_all()?;
        drop(out);
        if create_only {
            if let Err(error) = std::fs::hard_link(&tmp, path)
                && error.kind() != ErrorKind::AlreadyExists
            {
                return Err(error.into());
            }
        } else {
            std::fs::rename(&tmp, path)?;
        }
        Ok(())
    })();
    if create_only || result.is_err() {
        let _ = std::fs::remove_file(tmp);
    }
    result
}

#[cfg(test)]
#[path = "chief_engine_mirror_tests.rs"]
mod tests;
